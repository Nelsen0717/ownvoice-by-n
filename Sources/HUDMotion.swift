import Foundation
import CoreGraphics

/// 錄音浮窗的形狀：每個狀態一個輪廓，讓人不讀字也知道現在在哪一步。
enum HUDShape: Equatable {
    /// 等你開口（含啟動麥克風）：只有品牌標記的小圓，慢慢呼吸。
    case waiting
    /// 聽到你說話：直條跟著音量跳，右邊是秒數。
    case listening
    /// 處理中：三段進度線「辨識、整理、貼入」。
    case processing
    /// 貼好：勾＋「已貼入 App」，約一秒後縮回只有勾的小圓。
    case delivered
    /// 其他要讀字或有按鈕的提示：寬的樣子。
    case notice
}

/// 進度線每一段的狀態。只跟真實狀態走，不用計時器假裝進度。
enum HUDStep: Equatable { case done, active, upcoming }

/// 決定浮窗長相需要的全部輸入。不依賴畫面，方便測試。
struct HUDInputs: Equatable {
    var stage: WorkStage
    var status: String
    var feedback: VoiceFeedback = .none
    var mode: InputMode = .dictation
    /// 這次錄音是否已經偵測到說話（由 view 記住，每次新錄音重置）。
    var heardSpeech = false
    var elapsed: Double = 0
    var deliveryApp = ""
    var appliedTerms: [String] = []
    var appliedLearned: [String] = []
    var shortcutLabel = ""
    var reduceMotion = false
    /// 貼好之後是否已縮回小圓（由 view 記住）。
    var deliveredCollapsed = false
}

struct HUDPresentation: Equatable {
    var shape: HUDShape
    /// 只有處理中有三段；其他狀態是空的。
    var steps: [HUDStep]
    /// 主要文字（等待與聆聽時不顯示，只給輔助使用）。
    var title: String
    /// 補充說明，用在 help 與輔助使用。
    var detail: String
    /// 非一般口述時顯示的兩個字：翻譯／問答／整理。
    var modeLabel: String?
    /// 膠囊寬度（高度固定 44）。
    var width: CGFloat
    /// 只剩標記或勾的小圓（或小圓加模式字）。
    var compact: Bool
    var breathes: Bool
    /// 減少動態效果時為 false：不伸縮、不呼吸，只淡入淡出。
    var animatesShape: Bool
    /// 貼好後要不要縮回小圓。套用學到的詞時不縮，免得按不到「忘記」。
    var collapsesAfterDelivery: Bool
    /// 是否顯示「收起提示」的小叉叉。
    var dismissible: Bool
    /// 啟動麥克風中。
    var arming: Bool

    static let height: CGFloat = 44
    enum Width {
        static let orb: CGFloat = 44
        static let orbWithMode: CGFloat = 82
        static let listening: CGFloat = 172
        static let listeningWithMode: CGFloat = 200
        static let processing: CGFloat = 214
        static let delivered: CGFloat = 214
        static let notice: CGFloat = 264
    }
    /// 浮窗面板固定的最大尺寸：比最寬的膠囊再留回彈與淡陰影的空間。
    static let canvas = CGSize(width: 296, height: 64)
    /// 貼好後停留多久再縮成只有勾。
    static let deliveredCollapseDelay: Double = 0.9

    static func clock(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        return "\(total / 60):" + String(format: "%02d", total % 60)
    }

    static func modeLabel(_ mode: InputMode) -> String? {
        mode == .dictation ? nil : mode.title
    }

    /// 處理中的標題，沿用原本依 status 判斷的寫法。
    static func workingTitle(_ status: String) -> String {
        if status.contains("啟動麥克風") || status.hasPrefix("說完會") { return "準備中" }
        if status.contains("貼入") || status.contains("貼回") { return "貼入中" }
        if status.contains("翻譯") { return "翻譯中" }
        if status.contains("想") { return status.contains("Claude") ? "問 Claude" : "思考中" }
        if status.contains("核對") { return "校對中" }
        return status.contains("辨識") || status.contains("聽寫") ? "辨識中" : "整理中"
    }

    /// 三段「辨識、整理、貼入」各自的狀態。
    static func steps(forWorkingTitle title: String) -> [HUDStep] {
        switch title {
        case "辨識中": return [.active, .upcoming, .upcoming]
        case "貼入中": return [.done, .done, .active]
        default: return [.done, .active, .upcoming]
        }
    }

    static func make(_ input: HUDInputs) -> HUDPresentation {
        let label = modeLabel(input.mode)
        let motion = !input.reduceMotion
        func base(_ shape: HUDShape, title: String, detail: String, width: CGFloat, compact: Bool = false,
                  steps: [HUDStep] = [], breathes: Bool = false, collapses: Bool = false,
                  dismissible: Bool = false, arming: Bool = false, modeLabel: String? = nil) -> HUDPresentation {
            HUDPresentation(shape: shape, steps: steps, title: title, detail: detail, modeLabel: modeLabel,
                            width: width, compact: compact, breathes: breathes && motion, animatesShape: motion,
                            collapsesAfterDelivery: collapses, dismissible: dismissible, arming: arming)
        }
        let finishHint = "再按 \(input.shortcutLabel) 結束 · \(Int(input.elapsed)) 秒"

        if input.stage == .recording {
            if input.heardSpeech {
                return base(.listening, title: "正在聽", detail: finishHint,
                            width: label == nil ? Width.listening : Width.listeningWithMode, modeLabel: label)
            }
            return base(.waiting, title: "等你開口", detail: finishHint,
                        width: label == nil ? Width.orb : Width.orbWithMode, compact: true,
                        breathes: true, modeLabel: label)
        }

        // 貼入成功的那一刻 stage 可能還沒回到 idle：成功提示優先。
        let successNow: Bool
        switch input.feedback { case .delivered, .applied: successNow = true; default: successNow = false }

        if input.stage == .working && !successNow {
            let title = workingTitle(input.status)
            if title == "準備中" {
                return base(.waiting, title: title, detail: input.status,
                            width: label == nil ? Width.orb : Width.orbWithMode, compact: true,
                            breathes: true, arming: true, modeLabel: label)
            }
            return base(.processing, title: title, detail: input.status, width: Width.processing,
                        steps: steps(forWorkingTitle: title))
        }

        let busy = input.stage != .idle
        switch input.feedback {
        case .delivered:
            let title = input.deliveryApp.isEmpty ? "文字已貼回" : "已貼入 \(input.deliveryApp)"
            let detail = input.appliedTerms.isEmpty ? "沒有送出。你改的用詞，原聲會留意。"
                : "已套用你改過的「\(input.appliedTerms.joined(separator: "、"))」"
            let collapsed = input.deliveredCollapsed
            return base(.delivered, title: title, detail: detail,
                        width: collapsed ? Width.orb : Width.delivered, compact: collapsed, collapses: true)
        case .applied(let term):
            return base(.notice, title: "照你上次改的：\(term)",
                        detail: "已套用「\(input.appliedLearned.joined(separator: "、"))」。不對就按忘記，以後不再自動改。",
                        width: Width.notice)
        case .learned(let term):
            return base(.notice, title: "記住了，\(term)", detail: "下次就用這個寫法。", width: Width.notice)
        case .forgotten:
            return base(.notice, title: "已忘記", detail: "不再套用這筆用詞。", width: Width.notice)
        case .saved(let reason):
            return base(.notice, title: "已存入原聲", detail: reason, width: Width.notice, dismissible: !busy)
        case .recovery(let reason):
            return base(.notice, title: "文字已保留", detail: reason, width: Width.notice, dismissible: !busy)
        case .issue(let reason):
            return base(.notice, title: "這次未完成", detail: reason, width: Width.notice, dismissible: !busy)
        case .permissionRequired(let reason):
            return base(.notice, title: "貼入權限失效", detail: reason, width: Width.notice, dismissible: !busy)
        case .nothingHeard:
            return base(.notice, title: "沒有聽到你說話", detail: "再按一次，靠近麥克風說就好。", width: Width.notice)
        case .none:
            // 收起或取消時正在淡出：縮回靜止的小圓，不再呼吸。
            return base(.waiting, title: "原聲 by N", detail: input.status, width: Width.orb, compact: true)
        }
    }
}

/// 第一次偵測到說話：連續兩格（約 0.16 秒）高於門檻才算；
/// 落在遲滯帶內維持計數，低於重置線才歸零，避免單一爆音或底噪觸發。
struct SpeechOnsetDetector: Equatable {
    /// level 是 (dBFS + 55) / 55；0.38 約 −34 dBFS，一般說話音量。
    static let onThreshold: Float = 0.38
    /// 約 −38.5 dBFS；介於兩者之間不加也不清。
    static let resetThreshold: Float = 0.30
    static let samplesNeeded = 2
    private(set) var heard = false
    private var streak = 0

    @discardableResult mutating func feed(_ level: Float) -> Bool {
        guard !heard else { return true }
        if level >= Self.onThreshold { streak += 1 }
        else if level < Self.resetThreshold { streak = 0 }
        if streak >= Self.samplesNeeded { heard = true }
        return heard
    }

    mutating func reset() { heard = false; streak = 0 }
}

/// 聆聽時直條的高度：最近幾格音量由右往左捲，每條再乘上固定的高低比例，
/// 讓條與條自然錯落；音量低於底噪線就全部貼平，安靜時不亂動。
struct LevelBars: Equatable {
    static let count = 11
    /// 約 −42 dBFS 以下視為安靜。
    static let floor: Float = 0.24
    /// 每條固定的高低比例（中間略高），不隨時間變，所以安靜時不會跳。
    static let weights: [Double] = [0.55, 0.78, 0.62, 0.92, 0.74, 1.0, 0.82, 0.66, 0.95, 0.7, 0.58]
    private(set) var samples: [Float] = Array(repeating: 0, count: count)

    init(samples: [Float]? = nil) {
        if let samples {
            let tail = Array(samples.suffix(Self.count))
            self.samples = Array(repeating: 0, count: Self.count - tail.count) + tail
        }
    }

    mutating func push(_ level: Float) {
        samples.removeFirst(); samples.append(level)
    }

    mutating func reset() { samples = Array(repeating: 0, count: Self.count) }

    /// 0…1，0 代表貼平。
    var heights: [Double] {
        samples.enumerated().map { index, level in
            let energy = Double(max(0, min(1, (level - Self.floor) / (1 - Self.floor))))
            // 小聲說話也要看得出在動：低段放大一點，高段不爆表。
            return pow(energy, 0.6) * Self.weights[index]
        }
    }
}
