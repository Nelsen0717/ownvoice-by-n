import SwiftUI
import AppKit

enum VoiceFeedback: Equatable {
    case none, delivered, learned(String), applied(String), forgotten, saved(String), recovery(String), issue(String), permissionRequired(String), nothingHeard
}

final class VoiceHUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // 膠囊會在固定大小的透明面板裡伸縮；系統陰影只照面板外框畫、跟不上形狀，
    // 所以一律關掉（不論誰設成 true），淡陰影改由 SwiftUI 貼著膠囊畫。
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        super.hasShadow = false
    }
    override var hasShadow: Bool {
        get { super.hasShadow }
        set { super.hasShadow = false }
    }
}

/// The approved acoustic N breathes with the microphone. No substitute logo.
struct VoiceRibbon: View {
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    var active: Bool
    var level: Float
    var processing = false
    var color: Color = accent
    // Used by the component renderer to inspect the same motion at fixed times.
    var previewPhase: Double? = nil
    var previewReducedMotion = false
    private var reduceMotion: Bool { systemReduceMotion || previewReducedMotion }
    @State private var smoothedLevel = 0.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !active || reduceMotion || previewPhase != nil)) { timeline in
            let phase = previewPhase ?? timeline.date.timeIntervalSinceReferenceDate * 3.6
            let energy = previewPhase == nil ? smoothedLevel : Double(max(0, min(level, 1)))
            Group {
            if let mark = BrandAssets.mark {
                if !active || reduceMotion {
                    Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(color)
                } else {
                    GeometryReader { geometry in
                        let count = min(96, max(24, Int(geometry.size.width)))
                        HStack(spacing: 0) {
                            ForEach(0..<count, id: \.self) { column in
                                let wave = sin(phase - Double(column) / Double(count - 1) * 5.2)
                                let gain = processing ? 0.90 + wave * 0.07 :
                                    0.66 + energy * (0.27 + wave * 0.07)
                                Image(nsImage: mark).renderingMode(.template).resizable().scaledToFit()
                                    .foregroundStyle(color)
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                                    .offset(x: -CGFloat(column) * geometry.size.width / CGFloat(count))
                                    .frame(width: geometry.size.width / CGFloat(count), alignment: .leading)
                                    .clipped()
                                    .scaleEffect(x: 1, y: gain)
                            }
                        }
                    }


                }
            }
            }.onChange(of: timeline.date) { _, _ in
                let target = Double(max(0, min(level, 1)))
                smoothedLevel += (target - smoothedLevel) * (target > smoothedLevel ? 0.48 : 0.20)
            }
        }.accessibilityHidden(true)
    }
}

struct VoiceHome: View {
    @ObservedObject var store: VoiceStore
    private var compact: Bool { !store.output.isEmpty || !store.generated.isEmpty }
    var body: some View {
        if compact {
            HStack(spacing: 16) {
                VoiceRibbon(active: store.busy, level: store.level, processing: store.stage == .working)
                    .frame(width: 68, height: 48)
                VStack(alignment: .leading, spacing: 6) {
                    Text(store.stage == .recording ? "正在聽你的聲音" : store.stage == .working ? "正在整理" : "隨時說，留在原處。")
                        .font(.system(size: 20, weight: .medium))
                    Text(store.shortcutReady ? "\(store.effectiveShortcut.label) · 開始或結束口述" : "快捷鍵未就緒 · 可先按右側試說")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button(store.stage == .recording ? "結束錄音" : "試說") { store.toggleRecording() }
                    .disabled(store.stage == .working)
                    .help(store.inputDeviceName)
            }.padding(20).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(red: 0.968, green: 0.970, blue: 0.951), in: RoundedRectangle(cornerRadius: 16))
        } else {
        VStack(spacing: 18) {
            HStack {
                Text("原聲隨行").font(.system(size: 11, weight: .medium)).tracking(2)
                Spacer()
                HStack(spacing: 5) {
                    Circle().fill(store.shortcutReady ? accent : .secondary).frame(width: 5, height: 5)
                    Text(store.shortcutReady ? "快捷鍵已就緒" : "快捷鍵未就緒")
                }.font(.system(size: 11)).foregroundStyle(.secondary)
            }
            VoiceRibbon(active: store.busy, level: store.level, processing: store.stage == .working)
                .frame(width: compact ? 130 : 220, height: compact ? 54 : 112).padding(.top, compact ? 0 : 8)
            Text(store.stage == .recording ? "正在聽你的聲音" : store.stage == .working ? "讓話語成形" : "留在你正在做的事裡。")
                .font(.system(size: compact ? 24 : 30, weight: .medium)).tracking(-0.8)
            Text(store.busy ? store.status : (store.effectiveShortcut.functionKey ? "點一下 fn 說話，再點一下，文字直接出現在游標處；按住說完放開也行。" : "按快捷鍵說話，再按一次，文字直接出現在游標處。"))
                .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(2)
            if store.typelessRunning && store.effectiveShortcut.functionKey && !store.busy {
                Text("Typeless 還開著，fn 鍵會兩邊同時觸發；先結束 Typeless。").font(.system(size: 12)).foregroundStyle(.orange)
            }
            if let summary = store.typelessSummary, summary.remaining > 0, !store.busy {
                Button("把 Typeless 的 \(summary.remaining) 筆口述搬進原聲") { store.importFromTypeless() }
                    .buttonStyle(.link).font(.system(size: 12))
            }
            HStack(spacing: 7) {
                ForEach(store.effectiveShortcut.keyCaps, id: \.self) { key in
                    Text(key).font(.system(size: 15, weight: .medium)).padding(.horizontal, 13).padding(.vertical, 9)
                        .background(.white, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(ink.opacity(0.12), lineWidth: 1))
                }
            }.padding(.vertical, 3).accessibilityElement(children: .ignore)
                .accessibilityLabel("\(store.effectiveShortcut.label)，開始或結束口述")
            if !compact { HStack(spacing: 10) {
                Text("說話"); Image(systemName: "arrow.right"); Text("直接輸入"); Image(systemName: "arrow.right"); Text("記住改字")
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.bottom, 5) }
            Divider()
            HStack {
                Text(store.inputDeviceName).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Button(store.stage == .recording ? "結束錄音" : "在這裡試說") { store.toggleRecording() }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(accent)
                    .disabled(store.stage == .working)
            }
        }.padding(24).frame(maxWidth: .infinity)
            .background(Color(red: 0.968, green: 0.970, blue: 0.951), in: RoundedRectangle(cornerRadius: 18))
        }
    }
}

/// 錄音浮窗：形狀跟著狀態變。等你開口是呼吸的小圓、聽到聲音彈開成直條、
/// 處理中是三段進度線、貼好收成勾。面板固定大小，膠囊在裡面伸縮置中，其餘完全透明。
struct RecordingHUD: View {
    static let size = NSSize(width: HUDPresentation.canvas.width, height: HUDPresentation.canvas.height)
    @ObservedObject var store: VoiceStore
    // 只給元件算圖用：固定某個瞬間，不靠計時與麥克風。
    var previewMode: InputMode? = nil
    var previewHeard: Bool? = nil
    var previewCollapsed: Bool? = nil
    var previewLevels: [Float]? = nil
    var previewPhase: Double? = nil
    var previewReducedMotion = false
    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @State private var onset = SpeechOnsetDetector()
    @State private var bars = LevelBars()
    @State private var deliveredCollapsed = false
    private let ivory = Color(red: 0.96, green: 0.95, blue: 0.89)
    private let green = Color(red: 0.07, green: 0.20, blue: 0.17)
    private var reduceMotion: Bool { systemReduceMotion || previewReducedMotion }
    private static let spring = Animation.spring(response: 0.3, dampingFraction: 0.76)

    private var presentation: HUDPresentation {
        HUDPresentation.make(HUDInputs(
            stage: store.stage, status: store.status, feedback: store.feedback,
            mode: previewMode ?? store.activeMode, heardSpeech: previewHeard ?? onset.heard,
            elapsed: store.elapsed, deliveryApp: store.deliveryApp,
            appliedTerms: store.lastAppliedTerms, appliedLearned: store.lastAppliedLearned.map(\.after),
            shortcutLabel: store.effectiveShortcut.label, reduceMotion: reduceMotion,
            deliveredCollapsed: previewCollapsed ?? deliveredCollapsed))
    }

    private enum ContentKey: Hashable { case waiting, listening, processing, deliveredWide, deliveredCompact, notice }
    private func key(_ p: HUDPresentation) -> ContentKey {
        switch p.shape {
        case .waiting: return .waiting
        case .listening: return .listening
        case .processing: return .processing
        case .delivered: return p.compact ? .deliveredCompact : .deliveredWide
        case .notice: return .notice
        }
    }

    var body: some View {
        let p = presentation
        let contentKey = key(p)
        ZStack {
            content(p).id(contentKey)
                .transition(p.animatesShape ? .opacity.combined(with: .scale(scale: 0.92)) : .opacity)
        }
        .animation(p.animatesShape ? Self.spring : .easeInOut(duration: 0.18), value: contentKey)
        .frame(width: p.width, height: HUDPresentation.height)
        .foregroundStyle(ivory)
        .background {
            Capsule().fill(.ultraThinMaterial)
            Capsule().fill(green.opacity(0.90))
        }
        .overlay(Capsule().strokeBorder(ivory.opacity(0.14), lineWidth: 1))
        .clipShape(Capsule())
        .compositingGroup()
        .shadow(color: .black.opacity(0.18), radius: 4, y: 1.5)
        // 減少動態效果：寬度直接換，只有內容淡入淡出。
        .animation(p.animatesShape ? Self.spring : nil, value: p.width)
        .help(p.detail)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(p.title)
        .accessibilityValue(p.detail)
        .frame(width: Self.size.width, height: Self.size.height)
        .onChange(of: store.stage) { old, new in
            // 每次新錄音重新判斷「聽到你說話」。
            if old == .idle || (new == .recording && old != .recording) { onset.reset(); bars.reset() }
        }
        .onChange(of: store.level) { _, level in
            guard store.stage == .recording, previewHeard == nil else { return }
            bars.push(level)
            if !onset.heard { onset.feed(level) }
        }
        .onChange(of: p.shape) { _, shape in
            if shape != .delivered { deliveredCollapsed = false }
        }
        .task(id: p.shape == .delivered && p.collapsesAfterDelivery) {
            guard p.shape == .delivered, p.collapsesAfterDelivery, previewCollapsed == nil, !deliveredCollapsed else { return }
            do { try await Task.sleep(nanoseconds: UInt64(HUDPresentation.deliveredCollapseDelay * 1_000_000_000)) } catch { return }
            deliveredCollapsed = true
        }
    }

    @ViewBuilder private func content(_ p: HUDPresentation) -> some View {
        switch p.shape {
        case .waiting: waiting(p)
        case .listening: listening(p)
        case .processing: processing(p)
        case .delivered: delivered(p)
        case .notice: notice(p)
        }
    }

    // MARK: 等你開口

    private func waiting(_ p: HUDPresentation) -> some View {
        let recording = store.stage == .recording
        // 啟動麥克風時點了不做事（finishRecording 只在錄音中生效），不用變灰。
        return Button { store.finishRecording() } label: {
            HStack(spacing: 6) {
                BreathingMark(color: ivory, breathes: p.breathes, previewPhase: previewPhase)
                    .frame(width: 26, height: 17)
                if let label = p.modeLabel {
                    Text(label).font(.system(size: 12, weight: .medium)).fixedSize()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(recording ? "等你開口，點一下結束錄音" : p.title)
        .help(recording ? "點一下結束錄音 · \(store.effectiveShortcut.label)" : "正在啟動麥克風")
    }

    // MARK: 聽到你說話

    private func listening(_ p: HUDPresentation) -> some View {
        let heights = (previewLevels.map { LevelBars(samples: $0) } ?? bars).heights
        return HStack(spacing: 8) {
            LevelBarsView(heights: heights, color: ivory, animate: !reduceMotion)
                .frame(height: 20)
            Spacer(minLength: 0)
            if let label = p.modeLabel {
                Text(label).font(.system(size: 11, weight: .medium)).foregroundStyle(ivory.opacity(0.62)).fixedSize()
            }
            Text(HUDPresentation.clock(store.elapsed))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .contentTransition(.numericText())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: Int(store.elapsed))
                .fixedSize()
            Button { store.finishRecording() } label: {
                Image(systemName: "stop.fill").font(.system(size: 9)).frame(width: 24, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(ivory.opacity(0.75))
            .accessibilityLabel("結束錄音").help("結束錄音 · \(store.effectiveShortcut.label)")
        }
        .padding(.leading, 16).padding(.trailing, 7)
    }

    // MARK: 處理中

    private func processing(_ p: HUDPresentation) -> some View {
        HStack(spacing: 10) {
            HUDProgressLine(steps: p.steps, color: ivory, reduceMotion: reduceMotion, previewPhase: previewPhase)
                .frame(width: 84, height: 3)
                .accessibilityHidden(true)
            Text(p.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                .id(p.title).transition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: p.title)
            Spacer(minLength: 0)
            Button { store.cancel() } label: {
                Image(systemName: "xmark").font(.system(size: 9)).frame(width: 24, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(ivory.opacity(0.75))
            .accessibilityLabel("取消").help("取消這次處理")
        }
        .padding(.leading, 18).padding(.trailing, 7)
    }

    // MARK: 貼好

    @ViewBuilder private func delivered(_ p: HUDPresentation) -> some View {
        if p.compact {
            Image(systemName: "checkmark").font(.system(size: 13, weight: .semibold))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            HStack(spacing: 8) {
                Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                Text(p.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 其他提示

    private func notice(_ p: HUDPresentation) -> some View {
        HStack(spacing: 9) {
            VoiceRibbon(active: false, level: 0, color: ivory).frame(width: 26, height: 17)
            Text(p.title).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            accessory
            if p.dismissible {
                Button { store.dismissFeedback() } label: {
                    Image(systemName: "xmark").font(.system(size: 9)).frame(width: 22, height: 30).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("收起提示，文字保留").help("收起提示，文字仍在最近的輸入")
            }
        }
        .padding(.leading, 14).padding(.trailing, 12)
    }

    @ViewBuilder private var accessory: some View {
        switch store.feedback {
        case .permissionRequired:
            Button("開啟設定") { store.openPastePermissionSettings() }.buttonStyle(.plain).font(.system(size: 11)).fixedSize()
        case .learned:
            Button("忘記") { store.undoLastLearnedTerm() }.buttonStyle(.plain).font(.system(size: 11)).fixedSize()
        case .applied:
            Button("忘記") { store.forgetLastAppliedTerms() }.buttonStyle(.plain).font(.system(size: 11)).fixedSize()
                .accessibilityLabel("忘記這次自動套用的用詞")
        case .issue:
            Button("查看") { store.viewSavedInput() }.buttonStyle(.plain).font(.system(size: 11)).fixedSize()
                .accessibilityLabel("查看未完成的原因與保留內容")
        case .saved:
            Button("帶過去") { store.recoverFromHUD() }.buttonStyle(.plain).font(.system(size: 11)).fixedSize()
        case .recovery:
            Button(NativePaste.trusted ? "帶過去" : "開啟設定") { store.recoverFromHUD() }.buttonStyle(.plain).font(.system(size: 11)).fixedSize()
        case .nothingHeard:
            Image(systemName: "mic.slash").font(.system(size: 12, weight: .medium)).foregroundStyle(ivory.opacity(0.7))
        default:
            Image(systemName: "checkmark").font(.system(size: 12, weight: .medium)).foregroundStyle(ivory.opacity(0.7))
        }
    }
}

/// 品牌標記慢慢呼吸：約三秒一次，縮放加透明度。減少動態效果時靜止。
private struct BreathingMark: View {
    var color: Color
    var breathes: Bool
    var previewPhase: Double?
    static let period = 3.0

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: !breathes || previewPhase != nil)) { timeline in
            let time = previewPhase ?? timeline.date.timeIntervalSinceReferenceDate
            let breath = breathes ? (1 - cos(2 * .pi * time / Self.period)) / 2 : 1
            VoiceRibbon(active: false, level: 0, color: color)
                .scaleEffect(0.86 + 0.14 * breath)
                .opacity(0.55 + 0.45 * breath)
        }
    }
}

/// 聆聽時的直條：只有十一個小膠囊，跟著音量更新，不逐幀重建。
private struct LevelBarsView: View {
    var heights: [Double]
    var color: Color
    var animate: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            ForEach(heights.indices, id: \.self) { index in
                Capsule().fill(color.opacity(0.92)).frame(width: 3, height: 3 + 15 * heights[index])
            }
        }
        .animation(animate ? .easeOut(duration: 0.12) : nil, value: heights)
        .accessibilityHidden(true)
    }
}

/// 三段進度線：完成是實心、進行中明暗慢慢起伏、還沒到是淡的。只跟真實狀態切換。
private struct HUDProgressLine: View {
    var steps: [HUDStep]
    var color: Color
    var reduceMotion: Bool
    var previewPhase: Double?
    static let period = 1.6

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24, paused: reduceMotion || previewPhase != nil || !steps.contains(.active))) { timeline in
            let time = previewPhase ?? timeline.date.timeIntervalSinceReferenceDate
            let pulse = reduceMotion ? 0.5 : (1 - cos(2 * .pi * time / Self.period)) / 2
            HStack(spacing: 4) {
                ForEach(steps.indices, id: \.self) { index in
                    Capsule().fill(color.opacity(opacity(steps[index], pulse: pulse)))
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: steps)
    }

    private func opacity(_ step: HUDStep, pulse: Double) -> Double {
        switch step {
        case .done: return 0.95
        case .active: return 0.30 + 0.50 * pulse
        case .upcoming: return 0.16
        }
    }
}
