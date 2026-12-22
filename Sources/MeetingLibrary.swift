import AppKit
import Foundation

// 會議清單、記錄頁、人物頁的資料層：畫面只跟 MeetingLibrary 講話。
// 讀：場次資料夾裡的 JSON 直接讀（背景執行緒）。改：一律走 engine/meeting_names.py 的 JSON 指令（docs/MEETING.md「給 App 的指令」），
// 指令回 ok:false 時把 error 那句話原樣給使用者看，畫面狀態不變。

// MARK: - 指令

struct MeetingCommandResult {
    let ok: Bool
    let json: [String: Any]
    let error: String?

    static func failure(_ message: String) -> MeetingCommandResult { MeetingCommandResult(ok: false, json: [:], error: message) }

    /// 引擎給機器看的錯誤種類（stale_preview／busy／line_not_found／recording）：畫面照這個判斷，不看錯誤句子裡的字。
    var code: String? { (json["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } }

    /// 指令印出來的那一行 JSON → 結果；讀不懂就當失敗。
    static func parse(_ stdout: String, exitCode: Int32) -> MeetingCommandResult {
        let line = stdout.split(separator: "\n").last.map(String.init) ?? ""
        guard let data = line.data(using: .utf8), let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return .failure(exitCode == 0 ? "整理工具回了看不懂的結果，這次什麼都沒改" : "整理工具沒有回應（結束碼 \(exitCode)），這次什麼都沒改")
        }
        if json["ok"] as? Bool == true { return MeetingCommandResult(ok: true, json: json, error: nil) }
        return MeetingCommandResult(ok: false, json: json, error: (json["error"] as? String) ?? "沒有改成，請再試一次")
    }
}

/// 跑一個會議指令。測試換成假的。
protocol MeetingCommandRunning {
    func run(_ arguments: [String]) async -> MeetingCommandResult
}

/// 真的：跟會後整理同一套（同一個 venv、沙盒不連網、同一份資料目錄）開 engine/meeting_names.py。
struct EngineMeetingCommands: MeetingCommandRunning {
    let root: URL
    let data: URL

    static func command(root: URL, data: URL, arguments: [String]) -> (executable: URL, arguments: [String], environment: [String: String]) {
        let python = root.appendingPathComponent(".venv/bin/python")
        // 指令名稱之後先放 --data-dir；呼叫端的位置參數一律在「--」後面（名字、標題可能以「-」開頭）
        let rest = arguments.isEmpty ? [] : [arguments[0], "--data-dir", data.path] + arguments.dropFirst()
        let args = ["-f", root.appendingPathComponent("engine/local-only.sb").path, python.path,
                    root.appendingPathComponent("engine/meeting_names.py").path] + rest
        var env = ProcessInfo.processInfo.environment
        env["OWNVOICE_DATA_DIR"] = data.path
        env["HF_HUB_OFFLINE"] = "1"; env["TRANSFORMERS_OFFLINE"] = "1"
        env["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        return (URL(fileURLWithPath: "/usr/bin/sandbox-exec"), args, env)
    }

    /// 一個指令最多等這麼久；到了就收掉子行程、回一句白話的錯（排隊在後面的指令與輪詢才不會一起卡住）。
    var timeout: TimeInterval = 45

    func run(_ arguments: [String]) async -> MeetingCommandResult {
        guard FileManager.default.isExecutableFile(atPath: root.appendingPathComponent(".venv/bin/python").path) else {
            return .failure("本機引擎尚未安裝，記錄現在不能改")
        }
        let command = Self.command(root: root, data: data, arguments: arguments)
        return await Self.runProcess(command.executable, command.arguments, environment: command.environment, directory: root, timeout: timeout)
    }

    /// 開子行程、同時讀 stdout 與 stderr（只讀一邊的話，另一邊寫滿管線會互卡）、逾時就收掉。
    static func runProcess(_ executable: URL, _ arguments: [String], environment: [String: String]? = nil, directory: URL? = nil,
                           timeout: TimeInterval) async -> MeetingCommandResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = executable
                p.arguments = arguments
                if let environment { p.environment = environment }
                if let directory { p.currentDirectoryURL = directory }
                let out = Pipe(), err = Pipe()
                p.standardOutput = out; p.standardError = err
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    continuation.resume(returning: .failure("整理工具開不起來：\(error.localizedDescription)"))
                    return
                }
                let box = OutputBox()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global().async { box.set(out: out.fileHandleForReading.readDataToEndOfFile()); group.leave() }
                group.enter()
                DispatchQueue.global().async { _ = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
                if group.wait(timeout: .now() + timeout) == .timedOut {
                    p.terminate()
                    if group.wait(timeout: .now() + 2) == .timedOut, p.isRunning { kill(p.processIdentifier, SIGKILL) }
                    p.waitUntilExit()
                    continuation.resume(returning: .failure("整理工具超過 \(Int(timeout)) 秒沒有回應，已經停掉。這一步可能沒有做成，請重新打開這一場看看再試"))
                    return
                }
                p.waitUntilExit()
                continuation.resume(returning: .parse(String(decoding: box.out, as: UTF8.self), exitCode: p.terminationStatus))
            }
        }
    }
}

private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(out: Data) { lock.lock(); data = out; lock.unlock() }
    var out: Data { lock.lock(); defer { lock.unlock() }; return data }
}

// MARK: - 場次清單

struct MeetingRunFailure: Equatable {
    let reason: String      // no_audio／disk_full／memory／model_missing／bad_file（某個檔壞了，要使用者自己移走）／unknown
    /// 某個檔壞了，重新整理救不回來，要使用者在 Finder 把它移走。
    var needsFinder: Bool { reason == "bad_file" }
    let text: String
    /// 引擎判斷得出原因才講；unknown 不講。
    var cause: String? { reason == "unknown" || text.isEmpty ? nil : text }
}

enum MeetingStatus: String {
    case recording, processing, ready, failed, tooShort = "too_short", interrupted, unreadable, unknown
}

struct MeetingPersonTag: Equatable {
    let id: String
    let display: String
    let status: String
    let share: Double
}

struct MeetingSummary: Identifiable, Equatable {
    let id: String            // 資料夾名稱
    let folder: URL
    let title: String?
    let started: Date?
    let seconds: Double?
    let length: String?
    let status: MeetingStatus
    let statusText: String
    let processed: Bool
    let people: [MeetingPersonTag]
    let unknown: Int
    let pendingSuggestions: Int
    let actions: Int
    let actionsDone: Int
    let editing: Bool
    let error: String?
    /// 標題怎麼來的：user（使用者取的）、auto（整理時自動取的）、default（「會議記錄 日期 時間」）。
    let titleSource: String
    /// 排了隊、整理還沒開跑。
    let queued: Bool
    /// 這一輪整理的開始時間（只有整理真的在跑才有）；「已經整理多久」只用它算。
    let runStarted: Date?
    /// 失敗的原因（引擎分類）：reason 是 unknown 時不講原因。
    let failure: MeetingRunFailure?

    /// 預設標題（「會議記錄 日期 時間」）只顯示「會議」：日期時間下面那行已經有了。
    var displayTitle: String { titleSource == "default" ? "會議" : MeetingFormat.title(title, started: started) }

    init(row: [String: Any], meetings: URL) {
        id = row["folder"] as? String ?? ""
        folder = meetings.appendingPathComponent(id, isDirectory: true)
        title = row["title"] as? String
        started = (row["started"] as? String).flatMap(MeetingFormat.parseLocal) ?? MeetingFormat.parseFolder(id)
        seconds = (row["seconds"] as? NSNumber)?.doubleValue
        length = row["length"] as? String
        status = MeetingStatus(rawValue: row["status"] as? String ?? "") ?? .unknown
        statusText = row["status_text"] as? String ?? ""
        processed = row["processed"] as? Bool ?? false
        people = (row["people"] as? [[String: Any]] ?? []).map {
            MeetingPersonTag(id: $0["id"] as? String ?? "", display: $0["display"] as? String ?? "", status: $0["status"] as? String ?? "",
                             share: ($0["share"] as? NSNumber)?.doubleValue ?? 0)
        }
        unknown = (row["unknown"] as? NSNumber)?.intValue ?? 0
        pendingSuggestions = (row["pending_suggestions"] as? NSNumber)?.intValue ?? 0
        actions = (row["actions"] as? NSNumber)?.intValue ?? 0
        actionsDone = (row["actions_done"] as? NSNumber)?.intValue ?? 0
        editing = row["editing"] as? Bool ?? false
        error = row["error"] as? String
        let hasTitle = !(title ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        titleSource = row["title_source"] as? String ?? (hasTitle ? "user" : "default")
        queued = row["queued"] as? Bool ?? false
        runStarted = (row["run_started"] as? String).flatMap(MeetingFormat.parseRunStarted)
        failure = (row["failure"] as? [String: Any]).flatMap { f in
            (f["reason"] as? String).map { MeetingRunFailure(reason: $0, text: f["text"] as? String ?? "") }
        }
    }

    /// 清單上那個小標籤：只講要他知道的一件事。
    var badge: (text: String, attention: Bool)? {
        switch status {
        case .recording: return ("錄音中", false)
        case .processing: return (queued ? "排隊等整理" : "整理中", false)
        case .failed: return ("失敗，可以重試", true)
        case .tooShort: return ("太短，沒有整理", false)
        case .interrupted: return ("錄到一半中斷", true)
        case .unreadable: return ("讀不到這一場", true)
        case .unknown: return nil
        case .ready:
            // 舊版整理的場次要先重新整理才能改名字，「不認識」對他沒有下一步：先講舊版
            if !processed { return ("舊版整理，沒有重點", false) }
            if unknown > 0 { return ("還有 \(unknown) 位不認識", true) }
            if pendingSuggestions > 0 { return ("有 \(pendingSuggestions) 條建議", true) }
            return nil
        }
    }
}

enum MeetingFormat {
    static let local: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f
    }()
    static let folderName: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "zh_TW"); f.dateFormat = "yyyy-MM-dd_HH-mm-ss"; return f
    }()
    static func parseLocal(_ text: String) -> Date? { local.date(from: String(text.prefix(19))) }
    static func parseFolder(_ name: String) -> Date? { folderName.date(from: String(name.prefix(19))) }
    static let runStamp: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"; return f
    }()
    /// sessions 的 run_started：當地時間、不帶時區（2026-11-23T14:05:09）。
    static func parseRunStarted(_ text: String) -> Date? { runStamp.date(from: String(text.prefix(19))) }

    /// 「11/21 14:30」；今年以外加年份。
    static func day(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        let year = cal.component(.year, from: now) == c.year ? "" : "\(c.year ?? 0)/"
        return String(format: "%@%d/%d %02d:%02d", year, c.month ?? 0, c.day ?? 0, c.hour ?? 0, c.minute ?? 0)
    }

    /// 「27 秒」「1 分 14 秒」「15 分」「2 小時」「2 小時 5 分」：十分鐘以下講到秒，再長講到分，不出現「0 分」。
    static func length(_ seconds: Double?) -> String {
        guard let seconds, seconds.isFinite, seconds < 3.6e8 else { return "" }
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return "\(s) 秒" }
        if s < 600 { return "\(s / 60) 分" + (s % 60 == 0 ? "" : " \(s % 60) 秒") }
        let m = Int((Double(s) / 60).rounded())
        if m < 60 { return "\(m) 分" }
        return "\(m / 60) 小時" + (m % 60 == 0 ? "" : " \(m % 60) 分")
    }

    /// 「整理了多久」「還要多久」：分鐘為單位。
    static func minutes(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds < 3.6e8 else { return "" }   // 轉整數前先擋（不合理的大數字不當掉）
        let m = Int((max(0, seconds) / 60).rounded())
        if m < 1 { return "不到 1 分鐘" }
        if m < 60 { return "\(m) 分鐘" }
        return "\(m / 60) 小時" + (m % 60 == 0 ? "" : " \(m % 60) 分鐘")
    }

    /// 標題是空的就用「會議」加開始時間。
    static func title(_ title: String?, started: Date?) -> String {
        let t = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        let when = day(started)
        return when.isEmpty ? "會議" : "會議 \(when)"
    }

    /// 播放與重點前的時間：「01:12」「1:02:03」。
    static func clock(_ t: Double) -> String {
        let s = t.isFinite && t > 0 ? Int(min(t, 3.6e8)) : 0
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }
}

// MARK: - 一場的記錄

struct MeetingSpeaker: Identifiable, Equatable {
    let id: String
    let display: String
    let status: String          // me／recognized／named／suggested／unknown
    let name: String?
    let share: Double
    let track: String
    let canRemember: Bool
    let suggestion: NameSuggestion?
    var voiceKnown: Bool = false

    struct Evidence: Equatable { let start: Double; let end: Double; let text: String }
    struct NameSuggestion: Equatable {
        let id: String; let names: [String]; let at: Double?
        var why: String? = nil
        var evidence: [Evidence] = []
        /// 建議從哪來：nil／一般是引擎猜的；"marked" 是錄音中點名退下來的；"present" 是在場名單（要從幾個名字裡選一個）。
        var kind: String? = nil
    }

    var isMe: Bool { status == "me" }
    /// 照現在的人物資料認得這位的聲音（引擎的 voice_known；忘記之後會變成 false）。
    var voiceRemembered: Bool { voiceKnown }
    /// 名字選單要不要給「記住他的聲音」。
    var offerRemember: Bool { !isMe && canRemember && !voiceKnown }
}

struct MeetingFix: Identifiable, Equatable {
    let id: String
    let kind: String            // name／term
    let heard: String
    let name: String
    let start: Double?
    let applied: Bool
    let dismissed: Bool
    var open: Bool { !applied && !dismissed }
}

struct MeetingLine: Identifiable, Equatable {
    let id: Int                 // transcript.json segments 的位置
    let start: Double
    let end: Double
    var text: String
    let source: String
    let speaker: String?
    /// 使用者用「改這句」動過（引擎的 edited）。
    var edited: Bool = false
    /// 原本聽到的字（跟 text 不一樣才有）：自動換字、全部取代、改這句都會留著。
    var heard: String? = nil
}

struct MeetingPoint: Identifiable, Equatable {
    let id: String
    let text: String
    let speaker: String?
    let start: Double?
    /// 「你記的」那一點按下的時刻（時:分:秒，牆上時間）。換得出這場的第幾秒就放在 start、這裡也留著；
    /// 畫面只顯示一個：有 start 顯示可以點的時間，沒有才顯示這個。文字本身不再帶開頭那段時間。
    var clock: String? = nil
}

/// 逐字稿裡「有聲音、但沒轉出字」的一段（會議時間，已經把相鄰或重疊的併在一起）。
/// 來源：process.json 的 skipped_chunks（辨識兩次都放棄的小段；時間是那一條錄音自己的，要加上 transcript.json 的 tracks[軌].offset），
/// 以及逐字稿裡 failed 的句子（辨識失敗的那一塊，時間已經是會議時間）。舊場次沒有這些欄位、格式不對、錄音檔不在：都當作沒有。
/// 它不是一句話：不在 MeetingDetail.lines 裡，所以不能改字、不能改說話人，也不會進複製與匯出（那些讀引擎寫的 md）。
struct MeetingGap: Identifiable, Equatable {
    let id: Int
    let start: Double
    let end: Double
    var seconds: Double { end - start }

    struct Piece: Equatable { let start: Double; let end: Double; let track: String? }

    /// 「這裡約 28 秒有聲音，但沒有轉出字」
    var text: String { "這裡約 \(MeetingFormat.length(seconds))有聲音，但沒有轉出字" }

    /// 相鄰（空隙不到 joinWithin 秒）或重疊的併成一段；太短（不到 1 秒）的不列。
    static let joinWithin: Double = 1.0
    static func merge(_ pieces: [Piece]) -> [MeetingGap] {
        let sorted = pieces.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var ranges: [(Double, Double)] = []
        for p in sorted {
            if let last = ranges.last, p.start <= last.1 + joinWithin {
                ranges[ranges.count - 1].1 = max(last.1, p.end)
            } else {
                ranges.append((p.start, p.end))
            }
        }
        return ranges.filter { $0.1 - $0.0 >= 1 }.enumerated().map { MeetingGap(id: $0.offset, start: $0.element.0, end: $0.element.1) }
    }

    /// 從 process.json 與 transcript.json 收集（還沒併）。每個欄位都不信：不是數字、不是有限的、倒過來的都略過；最多收 2000 筆。
    static func pieces(process: [String: Any], transcript: [String: Any], offsets: [String: Double], duration: Double) -> [Piece] {
        func piece(_ start: Any?, _ end: Any?, track: String?, shift: Double) -> Piece? {
            guard let a = MeetingFiles.number(start), let b = MeetingFiles.number(end), a.isFinite, b.isFinite, shift.isFinite,
                  abs(a) < 3.6e8, abs(b) < 3.6e8 else { return nil }
            let from = max(0, a + shift)
            var to = b + shift
            if duration.isFinite, duration > 0 { to = min(to, duration) }
            return to > from && (duration <= 0 || from < duration) ? Piece(start: from, end: to, track: track) : nil
        }
        var out: [Piece] = []
        for any in (process["skipped_chunks"] as? [Any] ?? []).prefix(2000) {
            guard let c = any as? [String: Any] else { continue }
            let track = c["track"] as? String
            if let p = piece(c["start"], c["end"], track: track, shift: track.flatMap { offsets[$0] } ?? 0) { out.append(p) }
        }
        for any in (transcript["segments"] as? [Any] ?? []) where out.count < 2000 {
            guard let s = any as? [String: Any], s["failed"] as? Bool == true else { continue }
            if let p = piece(s["start"], s["end"], track: s["source"] as? String, shift: 0) { out.append(p) }
        }
        return out
    }

    /// 逐字稿最上面那一行：「這場有 3 處、共約 2 分鐘沒有轉出字」（不到一分鐘講秒）。
    static func summary(_ gaps: [MeetingGap]) -> String? {
        guard !gaps.isEmpty else { return nil }
        let total = gaps.reduce(0) { $0 + $1.seconds }
        let how = total < 60 ? "\(max(1, Int(total.rounded()))) 秒" : "\(Int((total / 60).rounded())) 分鐘"
        return "這場有 \(gaps.count) 處、共約 \(how)沒有轉出字"
    }
}

struct MeetingTopic: Identifiable, Equatable {
    let id: Int
    let title: String
    let points: [MeetingPoint]
}

struct MeetingAction: Identifiable, Equatable {
    let id: Int                 // 第幾條，從 1 數（跟 check-action 一樣）
    let text: String
    let speaker: String?
    let start: Double?
    var done: Bool
}

/// 名字建議或寫法建議：記錄頁上一次只出一條。
enum MeetingSuggestion: Equatable, Identifiable {
    case name(speaker: String, display: String, id: String, names: [String], at: Double?)
    case fix(MeetingFix)

    var id: String {
        switch self { case .name(_, _, let id, _, _): return id; case .fix(let f): return f.id }
    }
    /// 「聽聽看」從哪裡放。
    var listenAt: Double? {
        switch self { case .name(_, _, _, _, let at): return at; case .fix(let f): return f.start }
    }
}

struct MeetingDetail: Equatable {
    /// 會議記錄最後一節：使用者開會時自己記的隨手記（原樣、帶時間）。畫面上跟重點分開，自成一塊。
    static let yoursTitle = "你記的"
    let folder: URL
    var title: String
    let started: Date?
    let seconds: Double
    let overview: String
    let sections: [MeetingTopic]
    /// 重點（不含「你記的」）。
    var topics: [MeetingTopic] { sections.filter { $0.title != Self.yoursTitle } }
    /// 「你記的」那一節；沒有就是 nil。
    var yours: MeetingTopic? { sections.first { $0.title == Self.yoursTitle && !$0.points.isEmpty } }
    var actions: [MeetingAction]
    var lines: [MeetingLine]
    let offsets: [String: Double]
    let speakers: [MeetingSpeaker]
    let fixes: [MeetingFix]
    var canUndo: Bool
    let diarized: Bool
    /// 有 notes.json（新版整理）。舊場次 false：沒有重點與待辦。
    var processed: Bool = true
    /// 引擎說這場是哪一種（processed／legacy／incomplete／unprocessed）、每個操作能不能做、不能做的原因、哪個檔壞了。
    var kind: String = "processed"
    var can: [String: Bool] = [:]
    var reason: String? = nil
    var broken: [String] = []
    /// 標題是誰取的：user（使用者改的）／auto（整理時自動取的）／default（只有日期時間的預設標題）。
    var titleSource: String = "user"
    /// notes.json 的 ok 是 false：整理沒做成，sections 裡可能只有「你記的」。
    var notesFailed: Bool = false
    /// notes.json 是整理沒做完時引擎補寫的、只有「你記的」（only_user_notes）：processed 是 false，畫面給「重新整理一次」。
    var onlyUserNotes: Bool = false
    /// 這一場是會議還是一個人講（session.json 的 kind，使用者選的）。一個人講的記錄頁不顯示「要做的事」。
    var sessionKind: MeetingKind = .meeting
    /// 種類是他會後自己定的（按過「這是會議」或改過種類）：不再問「好像只有你在講」。
    var kindConfirmed: Bool = false
    /// 逐字稿改過、重點還是照舊的字寫的（引擎的 notes_stale）；edits 是重點整理之後改了幾處（edits_since_summary）。
    var notesStale: Bool = false
    var editsSinceSummary: Int = 0
    /// process.json 的 people.looks_like_talk：好像只有一個人在講（只是提示，由使用者決定要不要改種類）。
    var looksLikeTalk: Bool = false
    /// 引擎說為什麼像一個人講（speakers 的 talk_hint.why）；舊引擎沒有。
    var talkHintWhy: String? = nil
    /// 引擎的 speakers 有沒有給 can_undo（eb8bc2d 起一律給；舊引擎沒分出說話者時不給，這時復原看這一場剛做過的步驟）。
    var undoReported = true
    /// 上一次整理重點花了幾秒（process.json 的 steps.summary）：「重新整理重點」估時間用。
    var summarySeconds: Double? = nil
    /// 電腦那條錄音被整理清掉時記錄頁那一句（process.json 的 system_audio.removed）；沒清是 nil。
    var systemAudioNote: String? = nil
    /// 0.9.19 新骨架（notes.json 的 outline，ok 才有）；引擎說的狀態（speakers 的 outline_status：ok／old／failed／talk／none，舊引擎沒有）。
    var outline: MeetingOutline? = nil
    var outlineState: String? = nil
    var outlineWhy: String? = nil
    /// sections 的點照原本順序攤平（不含「你記的」、不重排）：議題的 from.points 對這一份。文字是空的那一點佔位 nil。
    var flatPoints: [MeetingPoint?] = []
    /// 電腦那邊相同提示音略過幾次（speakers 的 system_sounds.skipped，0.9.18）。
    var systemSoundsSkipped: Int = 0
    /// 有聲音但沒轉出字的幾段（要有錄音可以聽才列）；逐字稿畫面照時間夾在句子之間。
    var gaps: [MeetingGap] = []

    /// 「重新整理重點」大約要多久（白話）；沒有紀錄就說幾分鐘。只會重寫改到的段落，所以通常更快。
    /// 「大約 3 分鐘」「不到 1 分鐘」「要幾分鐘」。
    var resummarizeEstimate: String {
        guard let s = summarySeconds, s.isFinite, s > 0 else { return "要幾分鐘" }
        return s < 60 ? "不到 1 分鐘" : "大約 \(MeetingFormat.minutes(s))"
    }

    /// 畫面上的標題：預設標題只寫「會議」（日期時間在下面那行已經有）。
    var displayTitle: String { titleSource == "default" ? "會議" : title }

    /// 按鈕能不能按：照引擎的 can；引擎沒給（舊引擎）時新版整理的都能、其他都不能。
    func allows(_ operation: String) -> Bool { can[operation] ?? (Self.newerOperations.contains(operation) ? false : processed) }
    /// 修字這一批才有的指令：舊版整理工具沒有，引擎沒明說可以就當不行（畫面不出這些按鈕）。
    static let newerOperations: Set<String> = ["edit_line", "replace", "resummarize", "outline_remove", "outline_check"]

    func speaker(_ id: String?) -> MeetingSpeaker? { id.flatMap { id in speakers.first { $0.id == id } } }
    func display(_ id: String?) -> String? { speaker(id)?.display }

    /// 還沒處理的建議，名字先、寫法後；畫面一次只出第一條。
    var suggestions: [MeetingSuggestion] {
        speakers.compactMap { sp in sp.suggestion.map { .name(speaker: sp.id, display: sp.display, id: $0.id, names: $0.names, at: $0.at) } }
            + fixes.filter(\.open).map { .fix($0) }
    }

    /// 同一條聲音上的其他人（「其實是另一位」「這一句不是他」只能選這些）。
    func others(than id: String) -> [MeetingSpeaker] {
        guard let me = speaker(id) else { return [] }
        return speakers.filter { $0.id != id && $0.track == me.track }
    }

    /// 錄音清掉的那幾條（逐字稿或時間軸有、錄音檔不在；例：整理時清掉的電腦聲音）。
    var silentTracks: Set<String> = []

    /// 這一條（mic／system）還有自己的錄音嗎。只用在專門聽某一位的入口（名字建議的「聽這一句」）：
    /// 點句子、寫法建議、確認卡照樣從那個時間播剩下的錄音（統籌 2026-11-28：點了沒聲音像壞掉，面對面的會議麥克風也收得到）。
    func canListen(track: String?) -> Bool { track.map { !silentTracks.contains($0) } ?? true }

    /// 錄音檔：有的才放（只有一條也能播）。
    var audioTracks: [(url: URL, offset: Double)] {
        ["mic", "system"].compactMap { name in
            let url = folder.appendingPathComponent("\(name).wav")
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return (url, offsets[name] ?? 0)
        }
    }

    static func == (a: MeetingDetail, b: MeetingDetail) -> Bool {
        a.folder == b.folder && a.title == b.title && a.actions == b.actions && a.lines == b.lines && a.speakers == b.speakers
            && a.fixes == b.fixes && a.canUndo == b.canUndo && a.sections == b.sections && a.overview == b.overview && a.processed == b.processed
            && a.kind == b.kind && a.can == b.can && a.reason == b.reason && a.broken == b.broken && a.titleSource == b.titleSource
            && a.notesFailed == b.notesFailed && a.onlyUserNotes == b.onlyUserNotes && a.sessionKind == b.sessionKind
            && a.kindConfirmed == b.kindConfirmed && a.notesStale == b.notesStale && a.editsSinceSummary == b.editsSinceSummary && a.looksLikeTalk == b.looksLikeTalk && a.talkHintWhy == b.talkHintWhy
            && a.summarySeconds == b.summarySeconds && a.systemAudioNote == b.systemAudioNote && a.silentTracks == b.silentTracks
            && a.outline == b.outline && a.outlineState == b.outlineState && a.outlineWhy == b.outlineWhy && a.flatPoints == b.flatPoints
            && a.systemSoundsSkipped == b.systemSoundsSkipped && a.gaps == b.gaps
    }
}

/// 整理中的場次做到哪一步（讀 process.json 的 steps 與 process.log 最後一次「開始整理」之後的進度行）。
struct MeetingProgress: Equatable {
    struct Step: Equatable { let title: String; let state: State; let detail: String? }
    enum State: Equatable { case done, now, later }
    let steps: [Step]
    let queued: Bool
    /// 這一輪整理的開始時間（sessions 的 run_started）；nil＝還沒開跑（排隊中或準備開始），不顯示步驟與已經多久。
    var began: Date? = nil

    /// 只有這一輪真的在跑（有 run_started）才讀 process.json 的步驟；排隊、準備開始都不讀（那是上一輪的）。
    static func load(_ folder: URL, queued: Bool, runStarted: Date?) -> MeetingProgress {
        guard let runStarted, !queued else { return MeetingProgress(steps: [], queued: queued) }
        return MeetingProgress(steps: read(folder).steps, queued: false, began: runStarted)
    }

    /// outline（0.9.19）只有這一輪真的做了這一步才列：做完了（steps 有）或紀錄裡有「[議題]」那一行；一個人講、舊引擎不列。
    static let order: [(key: String, title: String)] = [("asr", "辨識錄音"), ("speakers", "分出說話者"), ("summary", "整理重點與待辦"),
                                                        ("outline", "整理說定的事與議題"), ("names", "找名字建議")]

    static func read(_ folder: URL) -> MeetingProgress {
        let process = MeetingFiles.json(folder.appendingPathComponent("process.json"))
        let done = Set((process?["steps"] as? [String: Any] ?? [:]).keys)
        let log = (try? String(contentsOf: folder.appendingPathComponent("process.log"), encoding: .utf8)) ?? ""
        return make(done: done, log: log, started: process != nil)
    }

    /// 從之前整理好的場次估「整理一分鐘的錄音大約要幾秒」（中位數；錄音一分鐘以上、紀錄齊全的才算）。
    static func ratio(_ folders: [(folder: URL, seconds: Double?)]) -> Double? {
        let ratios: [Double] = folders.compactMap { item in
            guard let seconds = item.seconds, seconds >= 60,
                  let steps = MeetingFiles.json(item.folder.appendingPathComponent("process.json"))?["steps"] as? [String: Any] else { return nil }
            let total = steps.values.compactMap(MeetingFiles.number).reduce(0, +)
            return total > 0 && total.isFinite ? total / seconds : nil
        }.sorted()
        return ratios.isEmpty ? nil : ratios[ratios.count / 2]
    }

    /// 沒有之前的紀錄可以估時，整理一秒的錄音用 0.2 秒（實際發生過：6 小時半的會整理約 65 分鐘，約 0.17）。
    static let fallbackRatio: Double = 0.2

    /// 整理這一場大約要幾秒：用之前整理好的場次算出的速度（ratio）；沒有或不合理（不是正數、比錄音長三倍以上）就用 fallbackRatio。
    /// 錄音長度不合理（沒有、零、無限大）回 nil。跟 remaining 同一套速度，不另外寫一套。
    static func estimatedTotal(meetingSeconds: Double?, ratio: Double?) -> Double? {
        guard let meetingSeconds, meetingSeconds.isFinite, meetingSeconds > 0, meetingSeconds < 3.6e8 else { return nil }
        let useful = ratio.flatMap { $0.isFinite && $0 > 0 && $0 <= 3 ? $0 : nil } ?? fallbackRatio
        return meetingSeconds * useful
    }

    /// 還要多久（秒）；估不出來、或已經超過估計就 nil。
    static func remaining(meetingSeconds: Double?, ratio: Double?, elapsed: Double) -> Double? {
        guard let meetingSeconds, let ratio, meetingSeconds.isFinite, ratio.isFinite, elapsed.isFinite,
              meetingSeconds > 0, ratio > 0 else { return nil }
        let left = meetingSeconds * ratio - elapsed
        // 估出來比錄音長度的三倍還久、或不到一分鐘：不講
        guard left.isFinite, left >= 60, left <= meetingSeconds * 3 else { return nil }
        return left
    }

    static func make(done: Set<String>, log: String, started: Bool) -> MeetingProgress {
        let lines = log.components(separatedBy: "\n")
        let run = lines.lastIndex { $0.contains("開始整理 ==") || $0.contains("這一輪整理開始") }.map { Array(lines[($0 + 1)...]) } ?? lines
        func last(_ prefix: String, where test: (String) -> Bool = { _ in true }) -> String? { run.last { $0.hasPrefix(prefix) && test($0) } }
        func fraction(_ line: String?, unit: String) -> String? {
            guard let line, let range = line.range(of: #"第 (\d+)/(\d+) "#, options: .regularExpression) else { return nil }
            let parts = line[range].dropFirst(2).dropLast().split(separator: "/")
            guard parts.count == 2 else { return nil }
            return "第 \(parts[0]) \(unit)，共 \(parts[1]) \(unit)"
        }
        var detail: [String: String] = [:]
        if let asr = last("[", where: { $0.contains("小段") && !$0.hasPrefix("[整理]") }) {
            detail["asr"] = fraction(asr, unit: "段").map { (asr.hasPrefix("[system]") ? "電腦聲音，" : "") + $0 }
        }
        if let s = last("[整理]") { detail["summary"] = fraction(s, unit: "段") }
        // 先一塊一塊找說定的事（「[議題] 第 x/y 塊」），再一個一個寫議題（「[議題] 寫好第 x 個議題，共 y 個」）；其他行不顯示、留上一個進度
        let outline = last("[議題]")
        if outline != nil {
            let written = last("[議題] 寫好第"), counted = last("[議題] 第", where: { fraction($0, unit: "塊") != nil })
            let lastIndex = { (l: String?) in l.flatMap { line in run.lastIndex(of: line) } ?? -1 }
            if let written, lastIndex(written) > lastIndex(counted),
               let r = written.range(of: #"寫好第 \d+ 個議題，共 \d+ 個"#, options: .regularExpression) {
                detail["outline"] = String(written[r])
            } else {
                detail["outline"] = fraction(counted, unit: "塊")
            }
        }
        var reachedNow = false
        let steps = order.filter { $0.key != "outline" || done.contains("outline") || outline != nil }.map { item -> Step in
            if done.contains(item.key) { return Step(title: item.title, state: .done, detail: nil) }
            if !reachedNow && started { reachedNow = true; return Step(title: item.title, state: .now, detail: detail[item.key]) }
            return Step(title: item.title, state: .later, detail: nil)
        }
        // 開始時間不從紀錄推（會讀到上一輪的）：由 sessions 的 run_started 給
        return MeetingProgress(steps: steps, queued: !started)
    }
}

/// 失敗的場次：App 記下的原因（第一行是給人看的那句，後面是整理紀錄最後幾行）。
struct MeetingFailure: Equatable {
    let reason: String
    let details: String
    /// 引擎分類出來的原因（白話）；分類不出來是 nil，畫面就不講原因。畫面不自己比對紀錄的字串。
    var cause: String? = nil
    /// 要使用者自己在 Finder 移走壞掉的檔（引擎的 bad_file）：「在 Finder 顯示」放第一個。
    var movesFile: Bool = false
    /// 整理沒做成時 notes.json 裡照樣有的「你記的」：失敗頁也列出來，使用者記的東西不會看不到。
    var yours: [MeetingPoint] = []
    /// 不是失敗狀態、但其實沒有整理好（只有引擎補寫的「你記的」）：也給「重新整理一次」。
    var offerReprocess: Bool = false
    /// 「顯示詳細紀錄」裡的原文。
    var log: String { ([reason] + (details.isEmpty ? [] : [details])).joined(separator: "\n") }

    static func read(_ folder: URL) -> MeetingFailure {
        let app = MeetingFiles.json(folder.appendingPathComponent("app-process.json"))
        let text = (app?["error"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = text.components(separatedBy: "\n").filter { !$0.isEmpty }
        if lines.isEmpty {
            let tail = MeetingController.lastLines(of: folder.appendingPathComponent("process.log"), count: 4)
            lines = ["整理到一半停了"] + tail.components(separatedBy: "\n").filter { !$0.isEmpty && !$0.hasPrefix("==") }
        }
        return MeetingFailure(reason: lines.first ?? "整理沒有完成", details: lines.dropFirst().joined(separator: "\n"))
    }
}

enum MeetingFiles {
    static func json(_ url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func number(_ any: Any?) -> Double? { (any as? NSNumber)?.doubleValue }

    /// 替還沒命名的會議擬標題用的「主題」：引擎自己取的標題（title.json 的 auto）優先，沒有就用重點裡第一個議題或第一節的標題。
    /// 太長（不像標題）、空的、讀不到都回 nil（在背景執行緒呼叫；notes.json 可能很大）。
    static func topicHint(folder: URL) -> String? {
        if let auto = json(folder.appendingPathComponent("title.json"))?["auto"] as? String, let t = MeetingTitleHabit.clean(auto, limit: 24) { return t }
        guard let notes = json(folder.appendingPathComponent("notes.json")) else { return nil }
        if let outline = notes["outline"] as? [String: Any], outline["ok"] as? Bool == true {
            for case let topic as [String: Any] in outline["topics"] as? [Any] ?? [] {
                if let t = (topic["title"] as? String).flatMap({ MeetingTitleHabit.clean($0, limit: 24) }) { return t }
            }
        }
        for case let section as [String: Any] in notes["sections"] as? [Any] ?? [] {
            guard let title = section["title"] as? String, title != MeetingDetail.yoursTitle else { continue }
            if let t = MeetingTitleHabit.clean(title, limit: 24) { return t }
        }
        return nil
    }

    /// 次數欄位：不是合理的非負整數就當 0（不合理的大數字不當掉）。
    static func count(_ any: Any?) -> Int {
        guard let x = number(any), x.isFinite, x >= 0 else { return 0 }
        return Int(min(x, 1e9))
    }

    /// 讀一場的 transcript.json、notes.json（大檔，在背景執行緒呼叫）＋ speakers 指令的結果。
    /// 沒有 notes.json 的舊場次照樣回逐字稿與說話者（processed＝false，沒有重點與待辦）；連逐字稿都沒有才是 nil。
    /// titleSource：引擎清單（sessions）算好的「標題是誰取的」；這場沒有 title.json、notes.json 也沒記時才用它。
    static func detail(folder: URL, speakersView: [String: Any], fallbackTitle: String? = nil, titleSource engineSource: String? = nil) -> MeetingDetail? {
        guard let transcript = json(folder.appendingPathComponent("transcript.json")) else { return nil }
        let notesFile = json(folder.appendingPathComponent("notes.json"))
        let notes = notesFile ?? [:]
        // 整理沒做完時引擎補寫、只有「你記的」的 notes.json：不算整理過（看這個欄位，不看檔案在不在）
        let onlyUserNotes = notes["only_user_notes"] as? Bool == true
        let session = json(folder.appendingPathComponent("session.json")) ?? [:]
        let lines: [MeetingLine] = (transcript["segments"] as? [[String: Any]] ?? []).enumerated().compactMap { index, s in
            guard s["failed"] as? Bool != true, let start = number(s["start"]), let end = number(s["end"]) else { return nil }
            let text = s["text"] as? String ?? ""
            let heard = (s["heard"] as? String).flatMap { $0 == text ? nil : $0 }
            return MeetingLine(id: index, start: start, end: end, text: text, source: s["source"] as? String ?? "mic",
                               speaker: s["speaker"] as? String, edited: s["edited"] as? Bool == true, heard: heard)
        }
        let process = json(folder.appendingPathComponent("process.json")) ?? [:]
        let offsets = (transcript["tracks"] as? [String: Any] ?? [:]).compactMapValues { number(($0 as? [String: Any])?["offset"]) }
        let started = (session["started_local"] as? String).flatMap(MeetingFormat.parseLocal) ?? MeetingFormat.parseFolder(folder.lastPathComponent)
        let seconds = number(transcript["duration_seconds"]) ?? number(session["seconds"]) ?? (lines.last?.end ?? 0)
        let sections = (notes["sections"] as? [[String: Any]] ?? []).enumerated().map { i, s in
            let title = s["title"] as? String ?? ""
            if title == MeetingDetail.yoursTitle {
                // 「你記的」照引擎記下的順序，不重排
                return MeetingTopic(id: i, title: title, points: yoursPoints(s, index: i))
            }
            return MeetingTopic(id: i, title: title, points: (s["points"] as? [[String: Any]] ?? []).enumerated().compactMap { j, p in
                guard let text = p["text"] as? String else { return nil }
                return MeetingPoint(id: "\(i)-\(j)", text: text, speaker: p["speaker"] as? String, start: number(p["start"]) ?? number(p["t"]))
            }.enumerated().sorted { a, b in
                // 同一節照時間排；沒時間的留在原本的位置之後
                switch (a.element.start, b.element.start) {
                case let (x?, y?): return x != y ? x < y : a.offset < b.offset
                case (nil, nil): return a.offset < b.offset
                case (_?, nil): return true
                case (nil, _?): return false
                }
            }.map(\.element))
        }
        let actions = (notes["actions"] as? [Any] ?? []).enumerated().compactMap { i, any -> MeetingAction? in
            guard let a = any as? [String: Any], let text = a["text"] as? String else { return nil }
            return MeetingAction(id: i + 1, text: text, speaker: a["speaker"] as? String, start: number(a["start"]), done: a["done"] as? Bool == true)
        }
        // 標題是誰取的：引擎記在 title.json（user／auto）；改完標題當下清單可能還沒更新，所以先看這個檔
        let titleRecord = json(folder.appendingPathComponent("title.json"))
        let titleRecordSource: String? = titleRecord.map { r in
            let has = { (k: String) in !((r[k] as? String) ?? "").trimmingCharacters(in: .whitespaces).isEmpty }
            return has("user") ? "user" : has("auto") ? "auto" : "default"
        }
        let speakers: [MeetingSpeaker] = (speakersView["speakers"] as? [[String: Any]] ?? []).map { sp in
            let sug = (sp["suggestion"] as? [String: Any]).flatMap { s -> MeetingSpeaker.NameSuggestion? in
                guard let id = s["id"] as? String, let names = s["names"] as? [String], !names.isEmpty else { return nil }
                let evidence: [MeetingSpeaker.Evidence] = (s["evidence"] as? [[String: Any]] ?? []).compactMap { e in
                    guard let a = number(e["start"]), let b = number(e["end"]) else { return nil }
                    return .init(start: a, end: b, text: e["text"] as? String ?? "")
                }
                let at = evidence.first?.start ?? number(((s["at"] as? [Any])?.first as? [Any])?.first)
                return .init(id: id, names: names, at: at, why: s["why"] as? String, evidence: evidence, kind: s["kind"] as? String)
            }
            return MeetingSpeaker(id: sp["id"] as? String ?? "", display: sp["display"] as? String ?? "", status: sp["status"] as? String ?? "unknown",
                                  name: sp["name"] as? String, share: number(sp["share"]) ?? 0, track: sp["track"] as? String ?? "mic",
                                  canRemember: sp["can_remember"] as? Bool ?? false, suggestion: sug,
                                  voiceKnown: sp["voice_known"] as? Bool ?? (sp["status"] as? String == "recognized"))
        }
        let fixes: [MeetingFix] = (speakersView["fixes"] as? [[String: Any]] ?? []).compactMap { f in
            guard let id = f["id"] as? String, let heard = f["heard"] as? String, let name = f["name"] as? String else { return nil }
            return MeetingFix(id: id, kind: f["kind"] as? String ?? "name", heard: heard, name: name, start: number(f["start"]),
                              applied: f["applied"] as? Bool ?? false, dismissed: f["dismissed"] as? Bool ?? false)
        }
        let rawTitle = [session["title"] as? String, notes["title"] as? String, fallbackTitle].compactMap { $0 }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        // 「這一場好像只有你在講」：引擎的 talk_hint 優先；沒有這個欄位（舊場次、舊引擎）才看 process.json
        let talkHint = speakersView["talk_hint"] as? [String: Any]
        var detail = MeetingDetail(folder: folder, title: MeetingFormat.title(rawTitle, started: started), started: started,
                             seconds: seconds, overview: notes["overview"] as? String ?? "", sections: sections, actions: actions, lines: lines,
                             offsets: offsets, speakers: speakers, fixes: fixes, canUndo: speakersView["can_undo"] as? Bool ?? false,
                             diarized: (speakersView["status"] as? String) == "ok", processed: notesFile != nil && !onlyUserNotes,
                             kind: speakersView["kind"] as? String ?? (notesFile != nil && !onlyUserNotes ? "processed" : "legacy"),
                             can: (speakersView["can"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool },
                             reason: speakersView["reason"] as? String, broken: speakersView["broken"] as? [String] ?? [],
                             titleSource: titleRecordSource ?? (notes["title_source"] as? String) ?? engineSource ?? (session["title_source"] as? String)
                                ?? (((session["title"] as? String) ?? "").trimmingCharacters(in: .whitespaces).isEmpty ? "default" : "user"),
                             notesFailed: notesFile != nil && notes["ok"] as? Bool == false, onlyUserNotes: onlyUserNotes,
                             sessionKind: MeetingKind(rawValue: session["kind"] as? String ?? "") ?? .meeting,
                             kindConfirmed: session["kind_confirmed"] as? Bool == true,
                             // 引擎在讀單場的指令（speakers）給；沒給時看 notes.json、transcript.json 有沒有同名欄位
                             notesStale: (speakersView["notes_stale"] ?? notes["notes_stale"] ?? transcript["notes_stale"]) as? Bool ?? false,
                             editsSinceSummary: count(speakersView["edits_since_summary"] ?? notes["edits_since_summary"]
                                                      ?? transcript["edits_since_summary"]),
                             looksLikeTalk: talkHint.map { $0["show"] as? Bool == true }
                                ?? (process["people"] as? [String: Any])?["looks_like_talk"] as? Bool ?? false,
                             summarySeconds: number((process["steps"] as? [String: Any])?["summary"]))
        detail.talkHintWhy = (talkHint?["why"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        detail.undoReported = speakersView["can_undo"] is Bool
        detail.systemAudioNote = MeetingAudioCleanup.note(view: speakersView["system_audio"], folder: folder)
        detail.systemSoundsSkipped = count((speakersView["system_sounds"] as? [String: Any])?["skipped"])
        let outlineStatus = speakersView["outline_status"] as? [String: Any]
        detail.outlineState = outlineStatus?["state"] as? String
        detail.outlineWhy = (outlineStatus?["why"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        detail.outline = MeetingOutline.parse(notes["outline"], lines: lines)
        detail.flatPoints = flatPoints(notes)
        // 錄過、但錄音檔不在的那幾條：只在還有別條錄音時才標（整場都沒錄音檔本來就只能看文字）
        let recorded = Set(offsets.keys).union(lines.map(\.source)).filter { ["mic", "system"].contains($0) }
        let present = Set(detail.audioTracks.map { $0.url.deletingPathExtension().lastPathComponent })
        if !present.isEmpty { detail.silentTracks = recorded.subtracting(present) }
        // 沒轉出字的幾段：沒有錄音可以聽就不列；那一條錄音已經清掉的也不列
        if !present.isEmpty {
            let pieces = MeetingGap.pieces(process: process, transcript: transcript, offsets: offsets, duration: seconds)
                .filter { $0.track.map { !detail.silentTracks.contains($0) } ?? true }
            detail.gaps = MeetingGap.merge(pieces)
        }
        return detail
    }

    /// sections 的點攤平（照 notes.json 原本的順序、不含「你記的」；跟整場取代的 n:points:i.j 同一套編號）。
    static func flatPoints(_ notes: [String: Any]) -> [MeetingPoint?] {
        (notes["sections"] as? [Any] ?? []).enumerated().flatMap { i, any -> [MeetingPoint?] in
            guard let s = any as? [String: Any] else { return [] }
            guard s["title"] as? String != MeetingDetail.yoursTitle else { return [] }
            return (s["points"] as? [Any] ?? []).enumerated().map { j, any in
                guard let p = any as? [String: Any], let text = p["text"] as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return MeetingPoint(id: "f\(i)-\(j)", text: text, speaker: p["speaker"] as? String, start: number(p["start"]) ?? number(p["t"]))
            }
        }
    }

    /// 「你記的」那一節的每一點（引擎第四批的格式）：text 是使用者打的原文（保留換行、不帶時間），
    /// start 是錄音第幾秒（對不到錄音範圍是 null），wall 是按下那一刻的牆上時間（秒）。
    /// 時間只讀欄位，不從文字裡拆：使用者自己打的字剛好以「［12:30:00］」開頭也原樣顯示。
    static func yoursPoints(_ section: [String: Any], index i: Int) -> [MeetingPoint] {
        (section["points"] as? [[String: Any]] ?? []).enumerated().compactMap { j, p in
            guard let text = p["text"] as? String else { return nil }
            let start = number(p["start"]).flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            let clock = number(p["wall"]).flatMap { wallClock($0) }
            return MeetingPoint(id: "\(i)-\(j)", text: text, speaker: p["speaker"] as? String, start: start, clock: clock)
        }
    }

    /// 牆上時間（秒）→ 當地的時:分:秒；不合理的數字不顯示。
    static func wallClock(_ wall: Double) -> String? {
        guard wall.isFinite, (946_684_800.0...4_102_444_800.0).contains(wall) else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date(timeIntervalSince1970: wall))
    }

    /// 整理失敗頁也要看得到「你記的」：只讀 notes.json 的那一節（整理沒做成時引擎會補寫一份只有這一節的）。
    /// 引擎在 process.json 記下的失敗原因（state 是 failed 才算）。清單只在「失敗」的場次給原因；
    /// 只有「你記的」、清單看起來是好了的場次，原因從這裡拿，跟清單那句一樣是引擎寫的白話。
    static func processFailure(folder: URL) -> MeetingRunFailure? {
        guard let process = json(folder.appendingPathComponent("process.json")), process["state"] as? String == "failed",
              let f = process["failure"] as? [String: Any], let reason = f["reason"] as? String, !reason.isEmpty else { return nil }
        return MeetingRunFailure(reason: reason, text: (f["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func yours(folder: URL) -> [MeetingPoint] {
        let sections = json(folder.appendingPathComponent("notes.json"))?["sections"] as? [[String: Any]] ?? []
        guard let i = sections.firstIndex(where: { ($0["title"] as? String) == MeetingDetail.yoursTitle }) else { return [] }
        return yoursPoints(sections[i], index: i)
    }
}

// MARK: - 人物

struct MeetingPerson: Identifiable, Equatable {
    struct Appearance: Equatable { let folder: String; let title: String; let started: Date?; var speaker: String = "" }
    var id: String { isMe ? "\u{0}me" : name }
    let name: String
    let isMe: Bool
    let remembered: Bool
    let voiceSeconds: Double?
    let meetings: [Appearance]          // 新的在前

    /// 認不認得聲音（樣本太短就老實說）。
    var voiceText: String {
        if isMe { return remembered ? "認得你的聲音" : "還不認得你的聲音，多用幾次口述就會認得" }
        guard remembered else { return "還沒記住他的聲音" }
        if let s = voiceSeconds, s < MeetingPerson.enoughSeconds { return "還不太認得他的聲音，多開幾次會就會認得" }
        return "認得他的聲音"
    }

    /// 三種狀態：認得 2、還不太認得 1、還沒記住 0（畫面用文字深淺分）。
    var voiceLevel: Int {
        guard remembered else { return 0 }
        if !isMe, let s = voiceSeconds, s < MeetingPerson.enoughSeconds { return 1 }
        return 2
    }

    /// 少於這麼多秒的聲音樣本，認人還不穩（引擎比對的門檻是一群至少 4 秒；多記幾場會累積）。
    static let enoughSeconds: Double = 30

    /// 從場次清單與記住的人湊出人物頁：自己在最上面，其他人依上次出現的時間排。
    static func build(sessions: [MeetingSummary], remembered: [[String: Any]], selfKnown: Bool) -> [MeetingPerson] {
        var appearances: [String: [Appearance]] = [:]
        var meName: String?
        var meAppearances: [Appearance] = []
        for s in sessions where s.status == .ready {
            for p in s.people {
                let a = Appearance(folder: s.id, title: s.displayTitle, started: s.started, speaker: p.id)
                if p.status == "me" {
                    meAppearances.append(a)
                    if meName == nil && p.display != "我" { meName = p.display }
                } else if p.status == "recognized" || p.status == "named" {
                    appearances[p.display, default: []].append(a)
                }
            }
        }
        var people: [MeetingPerson] = []
        var seen = Set<String>()
        for row in remembered {
            guard let name = row["name"] as? String, row["me"] as? Bool != true else { continue }
            let key = name.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            let match = appearances.first { $0.key.lowercased() == key }?.value ?? []
            people.append(MeetingPerson(name: name, isMe: false, remembered: true, voiceSeconds: MeetingFiles.number(row["seconds"]), meetings: match))
        }
        for (name, list) in appearances where !seen.contains(name.lowercased()) {
            seen.insert(name.lowercased())
            people.append(MeetingPerson(name: name, isMe: false, remembered: false, voiceSeconds: nil, meetings: list))
        }
        people.sort { ($0.meetings.first?.started ?? .distantPast, $1.name) > ($1.meetings.first?.started ?? .distantPast, $0.name) }
        let me = MeetingPerson(name: meName ?? "我", isMe: true, remembered: selfKnown, voiceSeconds: nil, meetings: meAppearances)
        return [me] + people
    }
}

// MARK: - 資料層

/// 面板上「用這個名字」的結果。
enum MeetingTitleAccept: Equatable { case saved, alreadyNamed, failed }

/// 面板請記錄庫替某一場命名：寫之前重讀、走同一條改標題的路。沒有人接（handled 還是 false）就是失敗。
final class MeetingTitleAcceptRequest {
    let folder: URL
    let title: String
    var handled = false
    let reply: (MeetingTitleAccept) -> Void
    init(folder: URL, title: String, reply: @escaping (MeetingTitleAccept) -> Void) { self.folder = folder; self.title = title; self.reply = reply }
}

extension Notification.Name {
    static let meetingTitleAccept = Notification.Name("OwnVoice.meetingTitleAccept")
}

@MainActor
final class MeetingLibrary: ObservableObject {
    enum Route: Equatable { case list, people, terms, record(String) }

    struct UndoStep: Equatable {
        let action: String      // 引擎的動作名
        let label: String       // 「改標題」「把『說話者 3』改成『張雅婷』」
        var vocabulary: String? = nil   // 這一步順便加進字庫的詞（退回時一起拿掉）
        /// 這一步順便學起來的會議換字（原本沒有、這次才加的）：退回時一起拿掉。
        var learnedReplacement: String? = nil
        /// 右上角復原按鈕上的短字（「貨客 → 獲客（8 處）」）；沒有就用 label 截短。
        var short: String? = nil
    }

    /// 「重新整理一次」要先問：這一場、這次會丟掉的修改（引擎 reprocess-check 給的句子）。
    struct ReprocessAsk: Identifiable, Equatable {
        let summary: MeetingSummary
        let willLose: [String]
        /// 是「改成會議／一個人講」來問的：確認後先改種類再重新整理。nil 是一般的重新整理一次。
        var kind: MeetingKind? = nil
        /// 改種類只要重寫重點（這一場整理好了）：不重新轉一次錄音、不會丟掉修改；值是大約要多久。
        var notesOnly: String? = nil
        var id: String { summary.id }
    }

    @Published var route: Route = .list
    @Published private(set) var sessions: [MeetingSummary] = []
    @Published private(set) var loaded = false
    @Published var detail: MeetingDetail?
    @Published private(set) var progress: MeetingProgress?
    @Published private(set) var failure: MeetingFailure?
    @Published private(set) var loadingDetail = false
    @Published var working = false
    /// 指令失敗時給使用者看的那句話（指令自己寫的中文）。
    @Published var message: String?
    /// 一下子就收起來的確認（「已複製重點」「已退回：改標題」）。
    @Published private(set) var notice: String?
    /// 通知上的「復原」要退回哪一場（沒有就不出現按鈕）。
    @Published private(set) var noticeUndo: URL?
    private var noticeUndoLabel: String?
    @Published private(set) var people: [MeetingPerson] = []
    @Published private(set) var peopleUndo: (action: String, name: String, to: String?)?
    @Published var reprocessAsk: ReprocessAsk?
    /// 之前場次的整理速度（整理一秒錄音要幾秒），整理中那一頁估還要多久用。
    @Published private(set) var processingRatio: Double?
    /// 從使用者親手取過的標題學到的命名習慣（每次清單更新都重學，不存檔）。
    @Published private(set) var titleHabit = MeetingTitleHabit.empty
    /// 還沒命名的場次的「主題」（場次資料夾名 → 主題；空字串＝讀過了、沒有）。只替沒有已確認名字的與會者的場次讀。
    @Published private(set) var titleTopics: [String: String] = [:]
    var undoSteps: [String: [UndoStep]] = [:]
    private var titleAcceptObserver: NSObjectProtocol?

    // 修字與學詞（MeetingWordFix.swift）
    /// 確認卡（全部取代、可能聽錯的詞、「要改什麼？」都走這一張）。
    @Published var replaceAsk: MeetingReplaceAsk?
    /// 這一場可能聽錯的詞（引擎 suggest-fixes 的提議；按了才改）。
    @Published var wordSuggestions: [MeetingWordSuggestion] = []
    /// 這一場出現的英文詞（spot-words）。
    @Published var spotWords: [MeetingSpotWord] = []
    var wordSuggestionsKey: String?
    /// 會議用詞與自動換字（「用詞」那一頁）。
    @Published var terms: MeetingTermsList?
    /// 正在只重寫重點的那一場。
    @Published var resummarizing: MeetingResummarizeRun?
    /// 「這一場好像只有你在講」按過「不用」的場次（這次開 App 內不再問）。
    @Published var talkHintDismissed: Set<String> = []
    /// 通知上的「復原」要做的事（不是退回一場的那種，例如把剛拿掉的換字加回去）。
    @Published var noticeAction: (() async -> Void)?

    let commands: MeetingCommandRunning
    let meetingsDirectory: URL
    // 由 App 接上；測試換成假的。
    /// 排一場去重新整理，回傳實際發生的事（排進去、本來就在排隊、正在整理、正在錄）。
    var reprocess: (URL) -> MeetingReprocess = { _ in .queued }
    /// 不動任何東西，只問那一場現在排不排得進去（確認對話框按下去的當下再檢查一次）。
    var reprocessState: (URL) -> MeetingReprocess = { _ in .queued }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    var copy: (String) -> Void = { text in
        let board = NSPasteboard.general
        board.clearContents(); board.setString(text, forType: .string)
    }
    /// 「改，以後都記得」：把對的寫法加進個人字庫；回傳是不是新加的（退回時只拿掉新加的）。
    var rememberTerm: (String) async -> Bool = { _ in false }
    var forgetTerm: (String) -> Void = { _ in }
    /// 開始會議錄音的快捷鍵說法（空的就是只能從選單列）。
    var shortcutHint: () -> String = { "連按兩下右 ⌘" }
    /// 現在該不該輪詢：主視窗開著、而且在「會議」這一頁（App 接上；每一輪都再問一次）。
    var shouldPoll: () -> Bool = { true }
    var noticeSeconds: Double = 2.2
    /// 等重寫重點時多久看一次 process.json；過了 grace 秒還沒好，每 refresh 秒問一次清單（行程是不是還在）。測試調小。
    var resummarizeInterval: Double = 1.5
    var resummarizeGrace: Double = 15
    var resummarizeRefresh: Double = 3
    /// 「改成一個人講」沒做成的那句（寫在提示條上）。
    @Published var talkHintError: [String: String] = [:]
    /// 確認卡改字後等 0.3 秒重新找。
    var replacePreviewTask: Task<Void, Never>?
    /// 上一個 change() 沒做成的結果（看 code 用）。
    var lastFailure: MeetingCommandResult?
    /// 逐字稿正在改的那一句與草稿：放在資料層（不在逐字稿畫面裡），視窗跨過兩欄／單欄、畫面重建時改到一半的字還在。
    let lineEditor = MeetingLineEditor()
    private var noticeTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var listGeneration = 0
    private var detailGeneration = 0

    /// 指令一次跑一個：改資料的指令會拿著該場的整理鎖，這時候同時跑 sessions 會把那場看成「整理中」。
    private var commandTail: Task<MeetingCommandResult, Never>?
    func run(_ arguments: [String]) async -> MeetingCommandResult {
        let previous = commandTail
        let commands = self.commands
        let task = Task { () -> MeetingCommandResult in
            _ = await previous?.value
            return await commands.run(arguments)
        }
        commandTail = task
        return await task.value
    }

    /// 組指令：選項在前、位置參數一律放在「--」後面（名字、標題可能以「-」開頭）。
    static func command(_ name: String, _ positional: [String] = [], options: [String] = []) -> [String] {
        [name] + options + (positional.isEmpty ? [] : ["--"] + positional)
    }

    init(meetingsDirectory: URL, commands: MeetingCommandRunning) {
        self.meetingsDirectory = meetingsDirectory
        self.commands = commands
        observeTitleAccept()
    }

    var openFolder: URL? {
        if case .record(let id) = route { return meetingsDirectory.appendingPathComponent(id, isDirectory: true) }
        return nil
    }
    var openSummary: MeetingSummary? {
        if case .record(let id) = route { return sessions.first { $0.id == id } }
        return nil
    }

    // MARK: 清單

    func refresh() async {
        listGeneration += 1
        let generation = listGeneration
        let result = await run(Self.command("sessions"))
        guard generation == listGeneration else { return }
        loaded = true
        guard result.ok else { message = result.error; return }
        let rows = result.json["sessions"] as? [[String: Any]] ?? []
        let next = rows.map { MeetingSummary(row: $0, meetings: meetingsDirectory) }
        let before = openSummary?.status
        if next != sessions { sessions = next }
        relearnTitleHabit()
        await loadTitleTopics()
        people = MeetingPerson.build(sessions: sessions, remembered: rememberedRows, selfKnown: selfKnown)
        // 開著的那一場剛整理好、或剛失敗：重讀
        if let now = openSummary?.status, now != before, before != nil { await reloadDetail() }
        // 只在重整重點的那一場：記錄頁照樣開著，不讀進度頁
        else if let open = openSummary, open.status == .processing, let folder = openFolder, resummarizing?.folder != folder {
            let queued = open.queued, began = open.runStarted
            progress = await Task.detached { MeetingProgress.load(folder, queued: queued, runStarted: began) }.value
        }
    }

    // MARK: 還沒命名的標題建議

    /// 每次清單更新：從親手取過的標題（最近的在前）重新學習慣。沒有變就不重畫。
    private func relearnTitleHabit() {
        let habit = MeetingTitleHabit(sessions: sessions)
        if habit != titleHabit { titleHabit = habit }
    }

    /// 還沒命名、整理好、沒有已確認名字的場次：讀一次主題（背景讀檔）。不再需要的（已命名、已經有名字）就拿掉。
    private func loadTitleTopics() async {
        let needing = sessions.filter { $0.status == .ready && $0.titleSource == "default" && MeetingTitleHabit.confirmedNames($0.people).isEmpty }
        let ids = Set(needing.map(\.id))
        var next = titleTopics.filter { ids.contains($0.key) }
        let fresh = needing.filter { next[$0.id] == nil }.prefix(30).map { ($0.id, $0.folder) }
        if !fresh.isEmpty {
            let found = await Task.detached { fresh.map { ($0.0, MeetingFiles.topicHint(folder: $0.1) ?? "") } }.value
            for (id, topic) in found { next[id] = topic }
        }
        if next != titleTopics { titleTopics = next }
    }

    /// 還沒命名（引擎說標題來源是預設）而且整理好的場次，擬一個名字；其他都是 nil。擬的名字只用來顯示，不會自己寫進去。
    func titleSuggestion(for s: MeetingSummary) -> String? {
        guard s.titleSource == "default", s.status == .ready else { return nil }
        let topic = titleTopics[s.id].flatMap { $0.isEmpty ? nil : $0 }
        return titleHabit.suggest(date: s.started, people: MeetingTitleHabit.confirmedNames(s.people), topic: topic)
    }

    /// 清單或記錄頁開著時：有場次在整理或錄音就每幾秒看一次（整理好清單自己更新）；沒有就久久看一次。
    /// 每一輪先問 shouldPoll()：主視窗關了、切到別頁就自己停，不靠畫面的 onDisappear。
    func startPolling(busyInterval: Double = 3, idleInterval: Double = 30) {
        guard shouldPoll() else { return }
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.shouldPoll() else { self?.pollTask = nil; return }
                await self.refresh()
                let busy = self.sessions.contains { $0.status == .processing || $0.status == .recording }
                try? await Task.sleep(nanoseconds: UInt64((busy ? busyInterval : idleInterval) * 1_000_000_000))
            }
        }
    }

    func stopPolling() { pollTask?.cancel(); pollTask = nil }
    var polling: Bool { pollTask != nil }

    func showList() { route = .list }
    func showPeople() { route = .people; Task { await refreshPeople() } }

    func open(_ folder: URL) {
        route = .record(folder.lastPathComponent)
        detail = nil; progress = nil; failure = nil
        Task { await openCurrent() }
    }

    /// 清單還沒讀過就先讀清單，再看這一場是什麼狀態（不先把整理中的場次當成沒有記錄）。
    func openCurrent() async {
        if !loaded || sessions.isEmpty { await refresh() }
        await reloadDetail()
    }

    func reloadDetail() async {
        guard let folder = openFolder else { return }
        detailGeneration += 1
        let generation = detailGeneration
        loadingDetail = true
        defer { if generation == detailGeneration { loadingDetail = false } }
        guard let summary = openSummary else {
            if loaded {
                detail = nil; progress = nil
                failure = MeetingFailure(reason: "找不到這一場（可能已經丟到垃圾桶）", details: "")
            }
            return
        }
        switch summary.status {
        case .processing where resummarizing?.folder == folder && detail?.folder == folder:
            // 只在重寫重點：記錄頁照樣開著（進度在重點上方那一條）
            return
        case .processing, .recording:
            let queued = summary.queued, began = summary.runStarted
            let progress = await Task.detached { MeetingProgress.load(folder, queued: queued, runStarted: began) }.value
            guard generation == detailGeneration else { return }
            self.progress = progress
            detail = nil; failure = nil
            if processingRatio == nil { await loadRatio() }
            return
        case .failed, .interrupted, .tooShort, .unreadable:
            // 原因只用引擎分類的那句（沒有就不講）；App 自己寫的失敗一律只說沒有整理成功，原文進「顯示詳細紀錄」
            let (raw, yours) = await Task.detached { (MeetingFailure.read(folder), MeetingFiles.yours(folder: folder)) }.value
            var f = MeetingFailure(reason: "這場沒有整理成功", details: raw.log, cause: summary.failure?.cause,
                                   movesFile: summary.failure?.needsFinder == true)
            if summary.status == .tooShort { f = MeetingFailure(reason: "這場錄音太短，沒有整理", details: "") }
            if summary.status == .interrupted { f = MeetingFailure(reason: "這場錄到一半中斷了，還在等你決定要不要接著錄", details: "") }
            if summary.status == .unreadable { f = MeetingFailure(reason: "讀不到這一場", details: summary.error ?? "") }
            f.yours = yours
            guard generation == detailGeneration else { return }
            failure = f; detail = nil; progress = nil
            return
        default: break
        }
        let view = await run(Self.command("speakers", [folder.path]))
        let speakersView = view.ok ? view.json : [:]
        let title = summary.title, source = summary.titleSource
        let loaded = await Task.detached { MeetingFiles.detail(folder: folder, speakersView: speakersView, fallbackTitle: title, titleSource: source) }.value
        guard generation == detailGeneration, openFolder == folder else { return }
        progress = nil
        if let loaded, loaded.onlyUserNotes {
            // 整理沒做完（引擎只補寫了「你記的」）：不當成整理好了，走整理沒做成的頁，看得到「你記的」、可以重新整理一次
            // 原因照清單那句（引擎寫的白話）：清單沒給就讀 process.json；都沒有才只說沒有整理成功
            let run: MeetingRunFailure?
            if let known = summary.failure { run = known } else { run = await Task.detached { MeetingFiles.processFailure(folder: folder) }.value }
            guard generation == detailGeneration, openFolder == folder else { return }
            detail = nil
            failure = MeetingFailure(reason: "這場沒有整理成功", details: "", cause: run?.cause, movesFile: run?.needsFinder == true,
                                     yours: loaded.yours?.points ?? [], offerReprocess: true)
        } else if var loaded {
            // 復原照引擎回的 can_undo；只有舊引擎（eb8bc2d 之前，沒分出說話者時不回這個欄位）才退而
            // 看這一場在這個畫面裡剛做過、還沒退的步驟，引擎也說可以 undo 才顯示復原
            if !loaded.undoReported { loaded.canUndo = loaded.allows("undo") && !(undoSteps[folder.lastPathComponent] ?? []).isEmpty }
            detail = loaded; failure = nil
            if !loaded.canUndo { undoSteps[folder.lastPathComponent] = [] }
            refreshWordSuggestionsIfNeeded(loaded)
        } else {
            detail = nil
            failure = MeetingFailure(reason: "這場沒有逐字稿，可以重新整理一次", details: view.ok ? "" : (view.error ?? ""),
                                     yours: MeetingFiles.yours(folder: folder))
        }
    }

    /// 從之前整理好的場次估整理速度（背景讀檔）。
    func loadRatio() async {
        let items = sessions.filter { $0.status == .ready }.prefix(8).map { (folder: $0.folder, seconds: $0.seconds) }
        processingRatio = await Task.detached { MeetingProgress.ratio(Array(items)) }.value
    }

    // MARK: 會改資料的動作（全部走指令）

    /// 跑一個會改這場資料的指令：成功就記下這一步、重讀；失敗就把那句話給使用者看，畫面不動。
    @discardableResult
    func change(_ arguments: [String], action: String, label: String, short: String? = nil, reload: Bool = true, folder target: URL? = nil) async -> MeetingCommandResult? {
        guard let folder = target ?? openFolder else { return nil }
        working = true
        defer { working = false }
        let result = await run(arguments)
        lastFailure = result.ok ? nil : result
        guard result.ok else { message = result.error; return nil }
        // changed 只有明講 false（本來就是這樣）才不算一步；數字（改了幾處）照算
        if !Self.saidFalse(result.json["changed"]) {
            undoSteps[folder.lastPathComponent, default: []].append(UndoStep(action: action, label: label, short: short))
        }
        if reload, openFolder == folder { await reloadDetail() }
        Task { await refresh() }
        return result
    }

    /// 整理好面板上的「用這個名字」：寫之前重讀這一場現在的標題來源，使用者已經自己命名了就不寫；
    /// 寫的時候走跟記錄頁改標題同一條路（working、記一步可復原、重讀、清單更新）。面板用通知找到這裡（見 MeetingTitleAcceptRequest）。
    func acceptSuggestedTitle(folder: URL, title: String) async -> MeetingTitleAccept {
        let text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.unicodeScalars.count <= MeetingTitleHabit.maxLength else { return .failed }
        let listing = await run(Self.command("sessions"))
        guard listing.ok else { return .failed }
        let rows = (listing.json["sessions"] as? [[String: Any]] ?? []).map { MeetingSummary(row: $0, meetings: meetingsDirectory) }
        guard let me = rows.first(where: { $0.id == folder.lastPathComponent }) else { return .failed }
        if me.titleSource == "user" {
            Task { await refresh() }          // 清單與記錄頁跟上使用者自己取的名字
            return .alreadyNamed
        }
        if openFolder == folder, let d = detail, !d.allows("set_title") { return .failed }
        let label = "改標題（原本是「\(me.displayTitle)」）"
        guard await change(Self.command("set-title", [folder.path, text]), action: "set_title", label: label, folder: folder) != nil else { return .failed }
        show("已命名為「\(Self.short(text, limit: 30))」", undo: folder, undoLabel: label)
        return .saved
    }

    /// 收面板的通知：只接資料夾在自己這個會議目錄底下的請求；接了就當場標記（面板靠這個知道有人在管）。
    private func observeTitleAccept() {
        titleAcceptObserver = NotificationCenter.default.addObserver(forName: .meetingTitleAccept, object: nil, queue: nil) { [weak self] note in
            guard let request = note.object as? MeetingTitleAcceptRequest else { return }
            MainActor.assumeIsolated {
                guard let self,
                      request.folder.deletingLastPathComponent().standardizedFileURL.path == self.meetingsDirectory.standardizedFileURL.path,
                      !request.handled else { return }
                request.handled = true
                Task { @MainActor in request.reply(await self.acceptSuggestedTitle(folder: request.folder, title: request.title)) }
            }
        }
    }

    /// 改標題。空白＝清掉自己取的標題、回到預設（打出跟預設一模一樣的字也一樣，由引擎判斷）。
    /// 送出後照引擎回的 title／title_source 顯示（清掉時引擎會給回到的那個標題）。
    func setTitle(_ title: String) async {
        guard let folder = openFolder, let detail else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            guard detail.titleSource == "user" else { return }      // 本來就沒有自己取的標題：沒事可做
        } else {
            guard trimmed != detail.title else { return }                // 沒改（含打回預設的字、本來就是預設）
            guard trimmed != detail.displayTitle || detail.titleSource != "default" else { return }
        }
        let old = detail.title, oldSource = detail.titleSource
        if !trimmed.isEmpty { self.detail?.title = trimmed; self.detail?.titleSource = "user" }   // 先換上，指令失敗再換回來
        let label = trimmed.isEmpty ? "清掉標題（原本是「\(detail.displayTitle)」）" : "改標題（原本是「\(detail.displayTitle)」）"
        guard let result = await change(Self.command("set-title", [folder.path, trimmed]), action: "set_title", label: label, reload: false) else {
            if self.detail?.folder == folder { self.detail?.title = old; self.detail?.titleSource = oldSource }
            return
        }
        if self.detail?.folder == folder {
            if let shown = result.json["title"] as? String { self.detail?.title = shown }
            if let source = result.json["title_source"] as? String { self.detail?.titleSource = source }
        }
        await reloadDetail()
    }

    func checkAction(_ number: Int, done: Bool) async {
        guard let folder = openFolder, let i = detail?.actions.firstIndex(where: { $0.id == number }) else { return }
        let before = detail?.actions[i].done ?? false
        detail?.actions[i].done = done               // 勾下去馬上有反應
        let label = (done ? "勾掉" : "取消勾") + "「\(Self.short(detail?.actions[i].text ?? ""))」"
        if await change(Self.command("check-action", [folder.path, "\(number)", done ? "true" : "false"]), action: "check_action", label: label) == nil {
            if detail?.folder == folder, let j = detail?.actions.firstIndex(where: { $0.id == number }) { detail?.actions[j].done = before }
        }
    }

    /// 名字建議按「是」：定下名字，同時記住這位的聲音（引擎的 confirm）；確認的話要講清楚兩件事都做了。
    func acceptName(speaker: String, display: String, name: String) async {
        guard let folder = openFolder else { return }
        guard let result = await change(Self.command("confirm", [folder.path, speaker], options: ["--name=\(name)"]), action: "confirm",
                                        label: "把「\(display)」定成「\(name)」") else { return }
        show(result.json["remembered"] as? Bool == false ? "已把「\(display)」定成「\(name)」"
                                                          : "已把「\(display)」定成「\(name)」，也記住了聲音，之後開會會自動認出")
    }

    /// 「這不是待辦」：從待辦拿掉這一條（引擎的 remove-action，可以復原）。
    func removeAction(_ number: Int) async {
        guard let folder = openFolder, let action = detail?.actions.first(where: { $0.id == number }) else { return }
        await change(Self.command("remove-action", [folder.path, "\(number)"]), action: "remove_action",
                     label: "拿掉待辦「\(Self.short(action.text))」")
    }

    func dismiss(_ suggestion: MeetingSuggestion) async {
        guard let folder = openFolder else { return }
        let label: String
        switch suggestion {
        case .name(_, let display, _, let names, _): label = "不採用「\(display)」是「\(names.joined(separator: "／"))」"
        case .fix(let f): label = "不改「\(f.heard)」"
        }
        await change(Self.command("dismiss-suggestion", [folder.path, suggestion.id]), action: "dismiss_suggestion", label: label)
    }

    /// 改字建議按「改，以後都記得」：只改那一句的那個位置；專有名詞另外加進個人字庫，之後口述與會議都用這個寫法。
    func applyFix(_ fix: MeetingFix) async {
        guard let folder = openFolder else { return }
        guard await change(Self.command("apply-fix", [folder.path, fix.id]), action: "apply_fix",
                           label: "把「\(fix.heard)」改成「\(fix.name)」", reload: false) != nil else { return }
        if fix.kind == "term", await rememberTerm(fix.name) {
            let key = folder.lastPathComponent
            if var last = undoSteps[key]?.popLast() { last.vocabulary = fix.name; undoSteps[key]?.append(last) }
        }
        await reloadDetail()
    }

    func rename(speaker: String, from display: String, to name: String, remember: Bool) async {
        guard let folder = openFolder else { return }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { message = "名字不能是空的"; return }
        let label = clean == display ? "記住「\(clean)」的聲音" : "把「\(display)」改成「\(clean)」" + (remember ? "並記住聲音" : "")
        guard await change(Self.command("rename", [folder.path, speaker, clean], options: remember ? ["--remember"] : []),
                           action: "rename", label: label) != nil else { return }
        if remember { show("記住\(clean)的聲音了，之後開會會自動認出") }
    }

    func merge(_ speaker: String, from display: String, into other: MeetingSpeaker) async {
        guard let folder = openFolder else { return }
        await change(Self.command("merge", [folder.path, speaker, other.id]), action: "merge", label: "把「\(display)」併到「\(other.display)」")
    }

    func move(_ line: MeetingLine, to other: MeetingSpeaker) async {
        guard let folder = openFolder else { return }
        let at = String(format: "%.3f", (line.start + line.end) / 2)
        await change(Self.command("move", [folder.path, at, other.id]), action: "move", label: "把「\(Self.short(line.text))」改給「\(other.display)」")
    }

    // MARK: 復原

    /// 復原按鈕上的字：這一場上一步是什麼；這次開 App 之前做的只知道「上一步」。
    var undoLabel: String? {
        guard let folder = openFolder, detail?.canUndo == true else { return nil }
        return undoSteps[folder.lastPathComponent]?.last?.label ?? "上一步"
    }

    func undo() async {
        guard let folder = openFolder, detail?.canUndo == true else { return }
        working = true
        defer { working = false }
        let result = await run(Self.command("undo", [folder.path]))
        guard result.ok else { message = result.error; await reloadDetail(); return }
        let key = folder.lastPathComponent
        let step = undoSteps[key]?.popLast()
        let done = result.json["undone"] as? String
        if done == "dismiss_fix", result.json["terms_kept"] as? Bool == true {
            // 退回「以後都不要提」時用詞檔之後被別處改過：引擎不蓋，那一組還留著，要講清楚去哪裡拿掉
            if step?.action != done { undoSteps[key] = [] }
            show("這一場已經復原；「以後都不要提」那一組還留著，可以到「用詞」頁的「不再提的」拿掉。")
        } else if let step, step.action == done {
            if let word = step.vocabulary { forgetTerm(word) }
            // 引擎退回學起來的取代時，用詞檔已經放回原本那份（terms_restored）；那之後用詞又改過（terms_kept）才自己拿掉那一條
            if let learned = step.learnedReplacement, result.json["terms_restored"] as? Bool != true { await forgetLearnedReplacement(learned) }
            show("已退回：\(step.label)")
        } else {
            undoSteps[key] = []   // 對不起來（別的地方也改過）：之後的復原只說「上一步」
            show("已退回：\(Self.actionName(done))")
        }
        wordSuggestionsKey = nil   // 退回的可能是「這一場不再提」或改過的字：可能聽錯的詞重問一次
        await reloadDetail()
        Task { await refresh() }
    }

    static func actionName(_ action: String?) -> String {
        switch action {
        case "rename": return "改名字"
        case "confirm": return "確認名字"
        case "merge": return "合併說話者"
        case "move": return "把一句改給別人"
        case "apply_fix": return "改字"
        case "restore_fix": return "放回原本的字"
        case "set_title": return "改標題"
        case "check_action": return "勾待辦"
        case "remove_action": return "拿掉待辦"
        case "dismiss_suggestion": return "不採用建議"
        case "rename_person": return "改名字"
        case "forget_person": return "忘記一個人"
        case "edit_line": return "改一句"
        case "replace": return "全部取代"
        case "resummarize": return "重新整理重點"
        case "dismiss_fix": return "不再提一個詞"
        case "outline_remove": return "拿掉一條"
        case "outline_check": return "勾要做的事"
        default: return "上一步"
        }
    }

    // MARK: 清單上的動作

    func revealSession(_ s: MeetingSummary) { reveal(s.folder) }

    /// 「重新整理一次」：失敗的直接重試；整理好的（含舊版）先問引擎這次會丟掉哪些修改，再讓使用者確認。
    func askReprocess(_ s: MeetingSummary) async {
        guard s.status == .ready else { reprocessSession(s); return }
        guard let lose = await willLose(s) else { return }
        reprocessAsk = ReprocessAsk(summary: s, willLose: lose)
    }

    /// 引擎 reprocess-check：重新整理這一場會丟掉哪些修改；問不到（訊息已經給了）是 nil。
    private func willLose(_ s: MeetingSummary) async -> [String]? {
        let result = await run(Self.command("reprocess-check", [s.folder.path]))
        guard result.ok else { message = result.error; return nil }
        return (result.json["will_lose"] as? [[String: Any]] ?? []).compactMap { row -> String? in
            guard let text = row["text"] as? String else { return nil }
            if let why = row["why"] as? String, !why.isEmpty { return "\(text)（\(why)）" }
            return text
        }
    }

    /// 記錄頁把「這一場是會議／一個人講」改掉：要重新整理才會照新的種類，所以先問（會丟掉哪些修改照講）。
    /// 錄音中、整理中、跟現在一樣的，都不動。
    func askKindChange(_ s: MeetingSummary, to kind: MeetingKind) async {
        guard !working, kind != MeetingKind.read(s.folder) else { return }
        if let why = Self.cannotChangeKind(s.status, reprocessState(s.folder)) { message = why; return }
        // 整理好、開著的這一場：改種類只要重寫重點（不重新轉一次錄音、修改都留著），不用問引擎會丟掉什麼
        if s.status == .ready, let d = detail, d.folder.lastPathComponent == s.id, d.processed, d.allows("resummarize") {
            reprocessAsk = ReprocessAsk(summary: s, willLose: [], kind: kind, notesOnly: d.resummarizeEstimate)
            return
        }
        let lose = s.status == .ready ? await willLose(s) : []
        guard let lose else { return }
        reprocessAsk = ReprocessAsk(summary: s, willLose: lose, kind: kind)
    }

    /// 寫入這一場的種類（session.json 的 kind）；測試可以換。
    var writeKind: (MeetingKind, URL) -> Bool = { MeetingKind.write($0, to: $1) }
    /// 記下「種類是他自己定的」（session.json 的 kind_confirmed）：之後不再問「好像只有你在講」。測試可以換。
    var confirmKind: (URL) -> Bool = { MeetingKind.confirm($0) }

    /// 改種類之後重整：先把種類寫進 session.json；整理好的場次只重寫重點（notesOnly），其他走「重新整理一次」那條路。
    func resummarize(_ s: MeetingSummary, kind: MeetingKind, notesOnly: Bool = false) {
        // 對話框開著時狀態可能變了（開始錄、排進整理）：按下確認的當下再看一次，不對就照實講、不動。
        let state = reprocessState(s.folder)
        if let why = Self.cannotChangeKind(nil, state) { message = why; return }
        // 只重寫重點：種類交給引擎一起寫（resummarize --kind），復原時跟重點一起退
        // 改成「會議」才記下 kind_confirmed（startResummarize 裡、交給引擎之前）
        if notesOnly, state != .alreadyQueued {
            Task { await startResummarize(s.folder, why: "改成「\(kind.title)」了", kind: kind) }
            return
        }
        guard writeKind(kind, s.folder) else {
            message = "沒有改成「\(kind.title)」：這一場的錄音資料讀不到，或還在錄。"
            return
        }
        record("meeting_kind_changed", kind.rawValue)
        _ = confirmKind(s.folder)
        if state == .alreadyQueued {
            show("改成「\(kind.title)」了。這場本來就在排隊，輪到時會照新的種類整理：\(s.displayTitle)")
            return
        }
        reprocessSession(s)
    }

    /// 這一場現在不能改種類的原因（白話）；可以改是 nil。已經在排隊的可以改：輪到時就照新的種類。
    nonisolated static func cannotChangeKind(_ status: MeetingStatus?, _ state: MeetingReprocess) -> String? {
        if status == .recording || state == .recording { return "這場還在錄，錄完、整理好之後再改。" }
        if state == .processing { return "這場正在整理，整理完再改。" }
        if status == .processing && state != .alreadyQueued { return "這場正在整理，整理完再改。" }
        return nil
    }

    /// 流程診斷（只記事件名，不記內容）；App 接上。
    var record: (String, String) -> Void = { _, _ in }

    func reprocessSession(_ s: MeetingSummary) {
        switch reprocess(s.folder) {
        case .queued: show("已排進去重新整理：\(s.displayTitle)")
        case .alreadyQueued: show("這場本來就在排隊，輪到時就會整理：\(s.displayTitle)")
        case .processing: message = "這場正在整理，這次沒有再排一次；整理完可以再重新整理。"
        case .recording: message = "這場還在錄，沒有排去整理；錄完會自動整理。"
        }
        Task { try? await Task.sleep(nanoseconds: 400_000_000); await refresh() }
    }

    /// 丟到垃圾桶：動手前在這裡再把一次關（不靠畫面）——編號不是空的、路徑真的在 meetings/ 底下而且不是符號連結、
    /// 當下再問一次引擎這場不是錄音中、整理中或正在改。
    func trashSession(_ s: MeetingSummary) async {
        let refuse = { (why: String) in self.message = "沒有丟到垃圾桶：\(why)" }
        guard !s.id.isEmpty, !s.id.contains("/"), s.id != ".", s.id != ".." else { return refuse("這一場的編號不對") }
        let base = meetingsDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let target = meetingsDirectory.appendingPathComponent(s.id, isDirectory: true)
        guard target.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath().path == base.path else {
            return refuse("這一場不在會議記錄的資料夾裡")
        }
        let values = try? target.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard values?.isSymbolicLink == false, values?.isDirectory == true else { return refuse("這一場不是一般的資料夾") }
        let fresh = await run(Self.command("sessions"))
        guard fresh.ok else { return refuse(fresh.error ?? "現在讀不到場次狀態") }
        let row = (fresh.json["sessions"] as? [[String: Any]] ?? []).first { $0["folder"] as? String == s.id }
        let now = row.map { MeetingSummary(row: $0, meetings: meetingsDirectory) }
        if let now {
            if now.status == .recording { return refuse("這場正在錄音") }
            if now.status == .processing { return refuse("這場正在整理，等整理完再丟") }
            if now.editing { return refuse("這場正在改，等一下再試") }
        }
        do {
            try trash(target)
            if openFolder?.lastPathComponent == s.id { route = .list; detail = nil }
            sessions.removeAll { $0.id == s.id }
            show("已丟到垃圾桶：\(s.displayTitle)")
            Task { await refresh() }
        } catch {
            message = "沒有丟成：\(error.localizedDescription)"
        }
    }

    // MARK: 複製與匯出（讀場次裡的 md）

    enum CopyKind: String, CaseIterable {
        case highlights = "重點.md", transcript = "逐字稿.md", minutes = "會議記錄.md"
        var done: String {
            switch self { case .highlights: return "已複製重點"; case .transcript: return "已複製逐字稿"; case .minutes: return "已複製整份記錄" }
        }
    }

    func copyText(_ kind: CopyKind) {
        guard let folder = openFolder,
              let text = try? String(contentsOf: folder.appendingPathComponent(kind.rawValue), encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            message = "這場沒有\(kind.rawValue)，可以在清單上按「重新整理一次」"
            return
        }
        copy(text)
        show(kind.done)
    }

    func exportMarkdown() {
        guard let folder = openFolder, let detail else { return }
        let source = folder.appendingPathComponent(CopyKind.minutes.rawValue)
        guard FileManager.default.fileExists(atPath: source.path) else { message = "這場沒有會議記錄.md，可以先重新整理一次"; return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = Self.safeFileName(detail.title) + ".md"
        panel.allowedContentTypes = [.init(filenameExtension: "md") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: source, to: target)
            show("已匯出：\(target.lastPathComponent)")
        } catch { message = "沒有匯出成：\(error.localizedDescription)" }
    }

    static func safeFileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "－")
        return cleaned.trimmingCharacters(in: .whitespaces).isEmpty ? "會議記錄" : cleaned
    }

    // MARK: 人物

    private var rememberedRows: [[String: Any]] = []
    private var selfKnown = false

    func refreshPeople() async {
        let result = await run(Self.command("people"))
        if result.ok {
            rememberedRows = result.json["people"] as? [[String: Any]] ?? []
            selfKnown = (result.json["self_voice"] as? [String: Any])?["known"] as? Bool ?? false
            if let u = result.json["undo"] as? [String: Any], let action = u["action"] as? String {
                peopleUndo = (action, u["name"] as? String ?? "", u["to"] as? String)
            } else { peopleUndo = nil }
        } else { message = result.error }
        if sessions.isEmpty || !loaded { await refresh() } else {
            people = MeetingPerson.build(sessions: sessions, remembered: rememberedRows, selfKnown: selfKnown)
        }
    }

    func renamePerson(_ person: MeetingPerson, to name: String) async {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean != person.name else { return }
        working = true
        defer { working = false }
        let result = await run(Self.command("rename-person", [person.name, clean]))
        guard result.ok else { message = result.error; return }
        show("已把「\(person.name)」改成「\(clean)」")
        await refresh(); await refreshPeople()
    }

    func forgetPerson(_ person: MeetingPerson) async {
        working = true
        defer { working = false }
        let result = await run(Self.command("forget", [person.name]))
        guard result.ok else { message = result.error; return }
        show("已忘記「\(person.name)」的聲音")
        await refreshPeople()
    }

    /// 人物頁「記住他的聲音」：用他最近出現的那一場（那一場的 rename --remember，可以在那一場按復原退回）。
    func rememberVoice(_ person: MeetingPerson) async {
        guard let last = person.meetings.first(where: { !$0.speaker.isEmpty }) else {
            message = "\(person.name)還沒有出現在整理好的會議裡，沒有聲音可以記"; return
        }
        working = true
        defer { working = false }
        let folder = meetingsDirectory.appendingPathComponent(last.folder, isDirectory: true)
        let result = await run(Self.command("rename", [folder.path, last.speaker, person.name], options: ["--remember"]))
        guard result.ok else { message = result.error; return }
        show("記住\(person.name)的聲音了（用 \(MeetingFormat.day(last.started)) \(last.title) 那一場）", undo: folder,
             undoLabel: "記住\(person.name)的聲音", seconds: 8)
        await refresh(); await refreshPeople()
    }

    var peopleUndoLabel: String? {
        guard let u = peopleUndo else { return nil }
        if u.action == "rename_person" { return "把「\(u.to ?? "")」改回「\(u.name)」" }
        if u.action == "forget_person" { return "找回「\(u.name)」的聲音" }
        return "上一步"
    }

    func undoPeople() async {
        guard peopleUndo != nil else { return }
        working = true
        defer { working = false }
        let label = peopleUndoLabel ?? "上一步"
        let result = await run(Self.command("undo-person"))
        guard result.ok else { message = result.error; await refreshPeople(); return }
        let skipped = result.json["skipped"] as? [String] ?? []
        show(skipped.isEmpty ? "已退回：\(label)" : "已退回：\(label)（有 \(skipped.count) 場後來改過，沒有動）")
        await refresh(); await refreshPeople()
    }

    // MARK: 小工具

    /// 通知；帶 undo 的會在通知上給一顆「復原」（退回那一場最近的一步），停留久一點。
    func show(_ text: String, undo folder: URL? = nil, undoLabel: String? = nil, seconds: Double? = nil, action: (() async -> Void)? = nil) {
        notice = text
        noticeUndo = folder
        noticeUndoLabel = undoLabel
        noticeAction = action
        noticeTask?.cancel()
        let wait = seconds.map { max($0, noticeSeconds) } ?? noticeSeconds
        noticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.notice = nil
            self?.noticeUndo = nil
            self?.noticeAction = nil
        }
    }

    /// 通知上的「復原」：在那一場跑一次 undo（記住聲音那一步一起退回）。
    func undoNotice() async {
        if let action = noticeAction {
            noticeAction = nil; noticeUndo = nil
            await action()
            return
        }
        guard let folder = noticeUndo else { return }
        noticeUndo = nil
        // 就是開著的這一場：走一般的復原（復原按鈕上的字、順便學起來的換字一起退）
        if openFolder == folder, detail?.canUndo == true {
            await undo()
            return
        }
        working = true
        defer { working = false }
        let result = await run(Self.command("undo", [folder.path]))
        guard result.ok else { message = result.error; return }
        undoSteps[folder.lastPathComponent] = []
        show("已退回：\(noticeUndoLabel ?? Self.actionName(result.json["undone"] as? String))")
        if openFolder == folder { await reloadDetail() }
        await refresh(); await refreshPeople()
    }

    /// JSON 裡真的寫了 false（不是數字 0）。
    nonisolated static func saidFalse(_ any: Any?) -> Bool {
        guard let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return false }
        return !n.boolValue
    }

    static func short(_ text: String, limit: Int = 12) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}
