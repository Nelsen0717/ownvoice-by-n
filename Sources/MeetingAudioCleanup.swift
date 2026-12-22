import Foundation
import SwiftUI

/// 電腦聲音那條整場幾乎沒聲音時，會後整理完自動清掉那條錄音（2026-11 定案：自動清掉）。
/// 清不清是整理程式決定的（不到 30 秒而且不到整場的 0.5%）；畫面只負責：設定頁的開關、記錄頁講一句。
enum MeetingAudioCleanup {
    /// 偏好設定的鍵；沒設過就是開。
    static let key = "meetingAutoClearSystemAudio"
    static let settingsTitle = "電腦聲音整場幾乎沒聲音時，整理完自動清掉那條錄音"
    static let settingsNote = "電腦那邊整場有聲音的時間不到 30 秒、而且不到整場的 0.5% 才清，麥克風的錄音一定留著。線上會議如果對方整場只講幾句，也會被算進去；清掉之後對方那幾句的原聲就沒有了，只剩文字（點了會播麥克風錄到的聲音）。關掉只影響之後整理的會議。"

    static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: key) as? Bool ?? true }

    /// 記錄頁那一句。秒數照實（不到 1 秒不寫成 0 秒）；整場 0 秒寫「整場沒有聲音」；不知道秒數寫「幾乎沒有聲音」。
    static func removedNote(soundSeconds: Double?, micKept: Bool) -> String? {
        let sound: String
        switch soundSeconds {
        case .none: sound = "電腦那邊整場幾乎沒有聲音"
        case .some(let s) where !s.isFinite || s <= 0: sound = "電腦那邊整場沒有聲音"
        case .some(let s) where s < 0.5: sound = "電腦那邊整場只有不到 1 秒有聲音"
        case .some(let s): sound = "電腦那邊整場只有 \(Int(s.rounded())) 秒有聲音"
        }
        return sound + "，那條錄音已經清掉" + (micKept ? "；麥克風的錄音還在。" : "。")
    }

    /// speakers 最外層的 system_audio（後端讀的時候現算）：清掉過、而且錄音現在不在才有那一句。
    /// 使用者自己把錄音放回來（present 為真）就不講；沒清的那種不顯示 why（統籌 2026-11-28 決定，畫面保持乾淨）。
    static func note(view: Any?, folder: URL) -> String? {
        guard let info = view as? [String: Any], info["removed"] as? Bool == true, info["present"] as? Bool == false else { return nil }
        let seconds = (info["sound_seconds"] as? NSNumber).map(\.doubleValue)
        let mic = FileManager.default.fileExists(atPath: folder.appendingPathComponent("mic.wav").path)
        return removedNote(soundSeconds: seconds, micKept: mic)
    }
}

/// 設定頁「會議」那一段的開關：預設開；下面一行小字講條件與代價。
struct MeetingAudioCleanupSetting: View {
    @AppStorage(MeetingAudioCleanup.key) private var on = true
    var body: some View {
        Toggle(MeetingAudioCleanup.settingsTitle, isOn: $on)
        Text(MeetingAudioCleanup.settingsNote)
            .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
    }
}
