import Foundation

/// 測試與出圖用的暫時偏好設定網域：放在暫存資料夾裡、用完整個資料夾刪掉，不進 ~/Library/Preferences。
/// 實測：一般名字的網域就算 removePersistentDomain 再刪檔，cfprefsd 之後還會補寫一個空的
/// ~/Library/Preferences/<名字>.plist，久了累積幾百個。網域名稱用絕對路徑時，偏好設定檔就寫在那個路徑，
/// 不會出現在 ~/Library/Preferences。只處理自己開的暫時網域；App 正式的偏好設定（ai.nelsen.ownvoice…）不經過這裡。
enum TemporaryDefaults {
    /// 開一個新的暫時網域。suite 是暫存資料夾裡的一個絕對路徑（最後一段是 prefix）。
    static func make(_ prefix: String) -> (defaults: UserDefaults, suite: String) {
        precondition(!prefix.hasPrefix("ai.nelsen.") && !prefix.contains("/"), "暫時網域要用自己的名字")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ownvoice-defaults-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = folder.appendingPathComponent(prefix).path
        return (UserDefaults(suiteName: suite)!, suite)
    }

    /// 清掉網域的內容，再把整個暫存資料夾刪掉。
    static func remove(_ suite: String) {
        let folder = URL(fileURLWithPath: suite).deletingLastPathComponent()
        guard folder.lastPathComponent.hasPrefix("ownvoice-defaults-") else { return }
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        CFPreferencesAppSynchronize(suite as CFString)
        try? FileManager.default.removeItem(at: folder)
    }

    /// 清完之後還留著東西嗎（暫存資料夾，或 ~/Library/Preferences 裡同名的檔）。
    static func leftover(_ suite: String) -> Bool {
        let folder = URL(fileURLWithPath: suite).deletingLastPathComponent()
        let token = folder.lastPathComponent
        let prefs = (try? FileManager.default.contentsOfDirectory(atPath: NSHomeDirectory() + "/Library/Preferences")) ?? []
        return FileManager.default.fileExists(atPath: folder.path) || prefs.contains { $0.contains(token) }
    }
}
