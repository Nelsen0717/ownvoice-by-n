import Foundation

/// A bounded local receipt of control flow, never document text or key contents.
@MainActor
final class FlowDiagnostics {
    private let file: URL
    private var rows: [[String: Any]] = []
    init(data: URL) { file = data.appendingPathComponent("flow-diagnostics.json") }

    func record(_ event: String, app: String = "", reason: String = "", counts: [String: Int] = [:]) {
        rows.append(["event": event, "app": app, "reason": reason,
                     "uptime": ProcessInfo.processInfo.systemUptime, "counts": counts])
        rows = Array(rows.suffix(80))
        guard let bytes = try? JSONSerialization.data(withJSONObject: ["schema": 1, "events": rows], options: [.sortedKeys]) else { return }
        do {
            // Apple silicon 的 macOS 真的會執行檔案保護等級：用 .completeFileProtectionUnlessOpen 寫出去的檔，
            // 螢幕一鎖就對其他行程一律 EPERM，接手的代理在他離開時什麼都讀不到；隱私靠下面的 0600 就夠。2026-10-31 實測後拿掉。
            try bytes.write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch { /* Diagnostics must never block dictation or overwrite user data. */ }
    }
}
