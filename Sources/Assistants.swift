import Foundation

/// 問答模式交給使用者自己的 Claude Code：用他的訂閱，不經過原聲的伺服器。
/// 只在使用者於設定明確選擇時使用；文字會離開這台電腦，設定頁有寫清楚。
enum ClaudeAssistant {
    static var executableCandidates: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [home + "/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", home + "/.npm-global/bin/claude"]
    }
    static var executable: String? { executableCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } }
    static var available: Bool { executable != nil }

    static func prompt(instruction: String, selection: String) -> String {
        if selection.isEmpty {
            return "用台灣繁體中文簡短回答，直接給答案，不要前言、不要客套、不要加標題。\n\n" + instruction
        }
        return "依照指示處理下面這段文字，只輸出處理後的結果，不加任何說明或引號。\n\n指示：" + instruction + "\n\n原文：\n" + selection
    }

    static func answer(instruction: String, selection: String, timeout: TimeInterval = 90) async throws -> String {
        guard let path = executable else {
            throw VoiceError.message("找不到 Claude Code 指令。請先安裝 Claude Code，或在設定把問答模式改回「這台 Mac」。")
        }
        let text = prompt(instruction: instruction, selection: selection)
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["-p", text, "--output-format", "text"]
                process.currentDirectoryURL = FileManager.default.temporaryDirectory
                var environment = ProcessInfo.processInfo.environment
                environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (environment["HOME"] ?? "") + "/.local/bin"
                process.environment = environment
                let output = Pipe(), errors = Pipe()
                process.standardOutput = output; process.standardError = errors
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(throwing: VoiceError.message("無法啟動 Claude Code：\(error.localizedDescription)")); return
                }
                let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                _ = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let timedOut = watchdog.isCancelled == false && process.terminationReason == .uncaughtSignal
                watchdog.cancel()
                guard process.terminationStatus == 0 else {
                    continuation.resume(throwing: VoiceError.message(timedOut ? "Claude 這次等太久，已停止；你的問題仍保留在紀錄。" : "Claude 這次沒有回答（代碼 \(process.terminationStatus)）。"))
                    return
                }
                continuation.resume(returning: String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
    }
}
