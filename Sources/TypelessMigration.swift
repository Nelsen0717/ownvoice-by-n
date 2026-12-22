import Foundation
import SQLite3

/// Typeless 留在這台 Mac 上的東西：設定檔與口述歷史。字典在它的雲端，這裡拿不到。
struct TypelessSettings: Equatable {
    var launchAtLogin: Bool?
    var sounds: Bool?
    var showInDock: Bool?
    var muteBackground: Bool?
    var translateTarget: String?
    var usesFunctionKey: Bool?

    /// 可以直接對應到原聲設定的項目數（翻譯目標與快捷鍵另外判斷）。
    var count: Int { [launchAtLogin, sounds, showInDock, muteBackground].compactMap { $0 }.count }

    static func parse(_ data: Data) -> TypelessSettings? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var settings = TypelessSettings()
        settings.launchAtLogin = object["launchAtSystemStartup"] as? Bool
        settings.sounds = object["enableInteractionSoundEffects"] as? Bool
        settings.showInDock = object["enableShowAppInDock"] as? Bool
        settings.muteBackground = object["enabledMuteBackgroundAudio"] as? Bool
        settings.translateTarget = object["translationModeTargetLanguageCode"] as? String
        if let bindings = object["featureShortcutBindings"] as? [String: Any], let keys = bindings["dictationMode"] as? [String] {
            settings.usesFunctionKey = keys == ["Fn"]
        }
        return settings
    }
}

struct TypelessRecord: Equatable {
    var id: UUID
    var text: String
    var mode: String
    var createdAt: Date
    var duration: Double

    var source: String {
        switch mode {
        case "voice_translation": return "typeless_translate"
        case "voice_command": return "typeless_ask"
        default: return "typeless"
        }
    }
}

enum TypelessArchive {
    static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Typeless")
    }
    static var databaseURL: URL { directory.appendingPathComponent("typeless.db") }
    static var settingsURL: URL { directory.appendingPathComponent("app-settings.json") }
    static var available: Bool { FileManager.default.fileExists(atPath: databaseURL.path) }

    static func settings(at url: URL = settingsURL) -> TypelessSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return TypelessSettings.parse(data)
    }

    /// 只讀已完成、有文字的紀錄。Typeless 可能同時開著並持有這個檔案：
    /// immutable 唯讀開啟不搶鎖、不寫 journal，也就不會動到它的資料。
    static func records(at url: URL = databaseURL) throws -> [TypelessRecord] {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        guard sqlite3_open_v2("file:" + url.path + "?immutable=1", &handle, flags, nil) == SQLITE_OK, let db = handle else {
            sqlite3_close(handle)
            throw VoiceError.message("打不開 Typeless 的紀錄檔。")
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let sql = "SELECT id, refined_text, mode, created_at, duration FROM history_v2 WHERE status = 'completed' ORDER BY created_at"
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw VoiceError.message("Typeless 的紀錄格式和預期不同：" + String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        var rows: [TypelessRecord] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            func column(_ index: Int32) -> String { sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "" }
            guard let id = UUID(uuidString: column(0)) else { continue }
            let text = column(1).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let created = column(3)
            guard let date = fractional.date(from: created) ?? plain.date(from: created) else { continue }
            let mode = column(2).isEmpty ? "voice_transcript" : column(2)
            rows.append(TypelessRecord(id: id, text: text, mode: mode, createdAt: date, duration: sqlite3_column_double(statement, 4)))
        }
        return rows
    }
}

enum TypelessImport {
    struct Summary: Equatable {
        var found: Int
        var imported: Int
        var remaining: Int
        var earliest: Date?
        var latest: Date?
        var seconds: Double
        var settings: TypelessSettings?
        var settingsToApply: Int
    }

    static func isImported(_ entry: Entry) -> Bool { entry.source.hasPrefix("typeless") }

    /// 搬進紀錄：同一筆不重複，新到舊排序。錄音是 .ogg，原聲播不了，所以不引用。
    static func merge(_ records: [TypelessRecord], into entries: [Entry]) -> (entries: [Entry], added: Int) {
        let existing = Set(entries.map(\.id))
        let fresh = records.filter { !existing.contains($0.id) }
            .map { Entry(id: $0.id, date: $0.createdAt, raw: $0.text, polished: $0.text, audio: nil, source: $0.source) }
        guard !fresh.isEmpty else { return (entries, 0) }
        return ((entries + fresh).sorted { $0.date > $1.date }, fresh.count)
    }

    static func summary(records: [TypelessRecord], entries: [Entry], settings: TypelessSettings?, settingsToApply: Int) -> Summary {
        let known = Set(entries.map(\.id))
        let remaining = records.filter { !known.contains($0.id) }.count
        return Summary(found: records.count, imported: entries.filter(isImported).count, remaining: remaining,
                       earliest: records.map(\.createdAt).min(), latest: records.map(\.createdAt).max(),
                       seconds: records.reduce(0) { $0 + max(0, $1.duration) }, settings: settings, settingsToApply: settingsToApply)
    }

    static func describe(_ summary: Summary) -> String {
        var parts: [String] = []
        if summary.found > 0 {
            var range = ""
            if let first = summary.earliest, let last = summary.latest { range = monthDay(first) + " 到 " + monthDay(last) + "，" }
            let hours = summary.seconds / 3600
            let length = hours >= 1 ? "約 \(Int(hours.rounded())) 小時" : "約 \(max(1, Int((summary.seconds / 60).rounded()))) 分鐘"
            parts.append("找到 \(summary.found) 筆口述（\(range)\(length)）")
            if summary.imported > 0 { parts.append(summary.remaining == 0 ? "都已經在原聲裡" : "其中 \(summary.imported) 筆已搬進來") }
        }
        if summary.settingsToApply > 0 { parts.append("\(summary.settingsToApply) 項設定和原聲目前不同") }
        return parts.isEmpty ? "Typeless 留下的資料都已經在原聲裡。" : parts.joined(separator: "；") + "。"
    }

    private static func monthDay(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "M 月 d 日"
        return formatter.string(from: date)
    }
}
