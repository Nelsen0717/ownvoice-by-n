import AppKit
import SwiftUI

// 開會中：錄音條滑鼠停一下才點得到，點了在錄音條正下方展開會議面板（第二輪計畫第 7 題）。
// 錄音條平常點得穿過去（它正好壓在最大化視窗的分頁列上）；錄音中用計時器看滑鼠位置（不需要任何權限、不用全域事件監聽），
// 停在錄音條上 0.3 秒才變成點得到。面板不搶焦點：點按鈕不拿鍵盤，點進文字框才接鍵盤（原聲不會變成最前面的 App）。

// MARK: - 停一下才點得到

/// 滑鼠停在錄音條上多久才點得到。不依賴畫面，方便測試。
/// 按著滑鼠經過（例如拖分頁）不算停留，免得放開時落在錄音條上。
struct IndicatorHoverGate: Equatable {
    static let dwell: TimeInterval = 0.3
    private(set) var enteredAt: TimeInterval?
    private(set) var clickable = false

    @discardableResult
    mutating func update(inside: Bool, pressed: Bool, now: TimeInterval) -> Bool {
        guard inside else { enteredAt = nil; clickable = false; return false }
        if clickable { return true }          // 已經點得到：按下去就是要點它
        if pressed { enteredAt = nil; return false }
        if enteredAt == nil { enteredAt = now }
        clickable = now - (enteredAt ?? now) >= Self.dwell
        return clickable
    }

    mutating func reset() { enteredAt = nil; clickable = false }
}

// MARK: - 面板放哪

enum MeetingLivePlacement {
    static let width: CGFloat = 400
    static let gap: CGFloat = 6
    static let inset: CGFloat = 8
    static let tallest: CGFloat = 560

    /// 面板開在錄音條下面還是上面：哪邊空間大開哪邊，一樣大開下面。
    /// 錄音條在螢幕上緣（預設位置）一定往下開；被拖到螢幕下半才往上開。
    static func opensBelow(indicator: NSRect, visible: NSRect) -> Bool {
        indicator.minY - visible.minY >= visible.maxY - indicator.maxY
    }

    /// 面板最高多高：不超過 560，也不超過錄音條到螢幕可用範圍邊緣（開的那一邊）。
    static func maxHeight(indicator: NSRect, visible: NSRect) -> CGFloat {
        let room = opensBelow(indicator: indicator, visible: visible)
            ? indicator.minY - gap - visible.minY - inset
            : visible.maxY - inset - indicator.maxY - gap
        return max(160, min(tallest, room))
    }

    /// 貼著錄音條（下面或上面）、置中；碰到可用範圍邊緣往內縮。
    static func frame(height: CGFloat, indicator: NSRect, visible: NSRect) -> NSRect {
        let h = min(height, maxHeight(indicator: indicator, visible: visible))
        var x = indicator.midX - width / 2
        x = min(max(x, visible.minX + inset), visible.maxX - inset - width)
        var y = opensBelow(indicator: indicator, visible: visible) ? indicator.minY - gap - h : indicator.maxY + gap
        y = max(min(y, visible.maxY - inset - h), visible.minY + inset)
        return NSRect(x: x.rounded(), y: y.rounded(), width: width, height: h.rounded(.up))
    }
}

// MARK: - 管錄音條與面板

@MainActor
final class MeetingLivePresenter: ObservableObject {
    /// 錄音條現在點得到（滑鼠停夠久）；錄音條上會多一句提示。
    @Published private(set) var hovering = false
    @Published private(set) var isOpen = false
    /// 展開收起的動態跟著這個走。
    @Published private(set) var revealed = false
    @Published private(set) var store: MeetingLiveStore?
    @Published private(set) var maxCardHeight: CGFloat = MeetingLivePlacement.tallest
    /// 面板開在錄音條下面（預設）還是上面（錄音條被拖到螢幕下半）；展開的動態從貼著錄音條的那一邊長出來。
    @Published private(set) var opensBelow = true
    /// 正在拖錄音條：這段時間不重算「滑鼠有沒有停在上面」，錄音條一直收得到滑鼠。
    private(set) var dragging = false
    /// 拖到一半沒收到「放開」就結束了（切到別的 App、鎖螢幕、錄音結束）：讓外面把現在的位置記下來、清掉視窗那邊的拖動狀態。
    var dragLost: () -> Void = {}

    /// 錄音條看滑鼠位置的頻率：停 0.3 秒才點得到，0.1 秒一次就夠（總開關開不開都一樣）。
    static let interval: TimeInterval = 0.1

    let windows: Bool
    /// 只在錄音中存在；不錄音時一定是 nil。
    private(set) var timer: Timer?
    private var gate = IndicatorHoverGate()
    private var lastButtons = 0
    private var panel: MeetingLivePanel?
    private var hideTask: Task<Void, Never>?
    private var endTask: Task<Void, Never>?
    private var inputDone: Task<Void, Never>?
    private var cardHeight: CGFloat = 0

    // 由 MeetingController 接上；測試可換。
    var mouse: () -> NSPoint = { NSEvent.mouseLocation }
    var buttons: () -> Int = { NSEvent.pressedMouseButtons }
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var indicatorFrame: () -> NSRect? = { nil }
    var indicatorScreen: () -> NSScreen? = { NSScreen.main }
    lazy var panelFrame: () -> NSRect? = { [weak self] in self?.panel?.isVisible == true ? self?.panel?.frame : nil }
    var setClickable: (Bool) -> Void = { _ in }
    var record: (String, String) -> Void = { _, _ in }
    var endingSeconds: Double = 3
    var hideDelay: Double = 0.24

    init(windows: Bool) { self.windows = windows }

    var isWatching: Bool { timer != nil }

    // MARK: 錄音開始、結束

    func recordingStarted(_ store: MeetingLiveStore) {
        endTask?.cancel(); endTask = nil
        if isOpen { close(animated: false) }
        self.store = store
        gate.reset(); lastButtons = 0
        abandonDrag()
        setHover(false)
        timer?.invalidate()
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)   // 選單打開時也照常看
        timer = t
    }

    /// 錄音結束：計時器馬上停、錄音條恢復點得穿過去；面板開著就停止輸入、顯示「結束了，正在整理」幾秒後收起。
    /// 回傳「還在排隊的動作送完了（最多 2 秒，沒排隊就馬上）」：錄音中的動作只有錄音還沒收尾時引擎才收。
    @discardableResult
    func recordingEnded() -> Task<Void, Never>? {
        timer?.invalidate(); timer = nil
        gate.reset()
        abandonDrag()   // 拖到一半錄音結束：放開的那一下可能收不到，不能卡在「正在拖」
        setHover(false)
        guard let store else { return nil }
        if endTask != nil { return inputDone }
        let wasOpen = isOpen
        let seconds = endingSeconds
        let drained = Task { await store.end() }
        inputDone = drained
        endTask = Task { [weak self] in
            await drained.value
            if wasOpen {
                self?.returnKeyboard()
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            }
            guard let self, !Task.isCancelled else { return }
            if self.store === store {
                self.close()
                self.store = nil
            }
            self.endTask = nil
            self.inputDone = nil
        }
        return drained
    }

    /// App 結束：什麼都不等。
    func shutdown() {
        timer?.invalidate(); timer = nil
        endTask?.cancel(); endTask = nil
        close(animated: false)
        store = nil
    }

    // MARK: 看滑鼠

    func tick() {
        let m = mouse(), b = buttons()
        if dragging {
            // 左鍵還按著：錄音條碰到螢幕邊緣停住、滑鼠繼續往外，也不能中途變回點得穿過去
            if b & 1 != 0 { lastButtons = b; return }
            // 左鍵已經放開、卻沒收到「拖完了」（拖到一半切到別的 App、鎖螢幕）：當作拖完，
            // 不然錄音條會一直接走滑鼠點擊，直到這場錄音結束
            abandonDrag()
            place()
        }
        let onIndicator = indicatorFrame()?.contains(m) ?? false
        setHover(gate.update(inside: onIndicator, pressed: b != 0, now: clock()))
        // 面板開著時，按在面板與錄音條以外的地方就收起（只看「剛按下去」那一下）
        if isOpen, b & 1 != 0, lastButtons & 1 == 0 {
            let inPanel = panelFrame()?.contains(m) ?? false
            if !inPanel && !onIndicator { close() }
        }
        lastButtons = b
    }

    private func setHover(_ value: Bool) {
        guard value != hovering else { return }
        hovering = value
        setClickable(value)
    }

    // MARK: 拖錄音條

    func dragBegan() {
        guard timer != nil else { return }
        dragging = true
        record("meeting_indicator", "drag")
    }

    /// 錄音條換了位置：面板開著就跟著走。
    func indicatorMoved() { place() }

    func dragEnded() {
        dragging = false
        place()
    }

    private func abandonDrag() {
        guard dragging else { return }
        dragging = false
        dragLost()
    }

    // MARK: 開、關

    func indicatorClicked() {
        guard timer != nil else { return }
        isOpen ? close() : open()
    }

    func open() {
        guard let store, store.phase == .live, !isOpen else { return }
        hideTask?.cancel(); hideTask = nil
        isOpen = true
        record("meeting_live_panel", "open")
        if store.pending == 0 { Task { await store.load() } }
        guard windows else { revealed = true; return }
        let panel = self.panel ?? makePanel(store)
        self.panel = panel
        place()
        panel.orderFrontRegardless()
        // 下一輪再改，彈簧才看得到從錄音條長出來
        DispatchQueue.main.async { [weak self] in self?.revealed = true }
    }

    func close(animated: Bool = true) {
        guard isOpen || panel?.isVisible == true else { return }
        isOpen = false
        revealed = false
        returnKeyboard()
        hideTask?.cancel()
        guard animated, windows else { panel?.orderOut(nil); return }
        let delay = hideDelay
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, !self.isOpen else { return }
            self.panel?.orderOut(nil)
        }
    }

    /// Esc：收起，鍵盤還給原本的 App。
    func escape() { close() }

    /// 要打字了（點標題、加人、打名字）：面板接鍵盤，但不啟用原聲。
    func takeKeyboard() {
        guard let panel, panel.isVisible, !panel.isKeyWindow else { return }
        panel.makeKey()
    }

    /// 打完字（Enter）：把鍵盤還回去，面板留著。
    func returnKeyboard() { panel?.returnKeyboard() }

    // MARK: 大小與位置

    func cardHeightChanged(_ height: CGFloat) {
        guard abs(height - cardHeight) > 0.5 else { return }
        cardHeight = height
        place()
    }

    private func place() {
        guard let panel, let indicator = indicatorFrame() else { return }
        let visible = (indicatorScreen() ?? NSScreen.main)?.visibleFrame ?? indicator.insetBy(dx: -600, dy: -800)
        let limit = MeetingLivePlacement.maxHeight(indicator: indicator, visible: visible)
        if abs(limit - maxCardHeight) > 0.5 { maxCardHeight = limit }
        let below = MeetingLivePlacement.opensBelow(indicator: indicator, visible: visible)
        if below != opensBelow { opensBelow = below }
        let height = cardHeight > 0 ? cardHeight : 200
        panel.setFrame(MeetingLivePlacement.frame(height: height, indicator: indicator, visible: visible), display: true)
        panel.invalidateShadow()
    }

    private func makePanel(_ store: MeetingLiveStore) -> MeetingLivePanel {
        let panel = MeetingLivePanel(contentRect: NSRect(x: 0, y: 0, width: MeetingLivePlacement.width, height: 200))
        panel.onEscape = { [weak self] in self?.escape() }
        let host = NSHostingView(rootView: MeetingLiveRoot(presenter: self))
        host.sizingOptions = []   // 視窗大小由這裡管（上緣貼著錄音條），不讓內容自己撐視窗
        panel.contentView = host
        return panel
    }
}

/// 會議面板的視窗：不搶焦點、浮在其他 App 上面（含全螢幕 App）、所有桌面都看得到、不進 ⌘` 循環、分享螢幕時不分享出去。
final class MeetingLivePanel: NSPanel {
    var onEscape: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        // 點按鈕不拿鍵盤；只有點到要鍵盤的東西（文字框）才變成接鍵盤的視窗
        becomesKeyOnlyIfNeeded = true
        isFloatingPanel = true
        level = .floating
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        isMovable = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        // 分享整個螢幕時不要把隨手記分享出去（Zoom、Teams、Meet 有沒有遵守要實機驗）
        sharingType = .none
        animationBehavior = .none
    }

    override func cancelOperation(_ sender: Any?) { onEscape() }

    /// 把鍵盤還給原本那個 App：先清掉文字框的焦點；面板還是接鍵盤的視窗，就移到後面再放回前面（不會變成接鍵盤）。
    func returnKeyboard() {
        guard isKeyWindow else { return }
        makeFirstResponder(nil)
        let visible = isVisible
        orderOut(nil)
        if visible { orderFrontRegardless() }
    }
}

// MARK: - 畫面

private struct LiveCardHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

private struct LiveScrollHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// 面板的最外層：跟著 presenter 換 store、量高度給視窗、展開收起的彈簧。
struct MeetingLiveRoot: View {
    @ObservedObject var presenter: MeetingLivePresenter
    var preview = MeetingLiveView.Preview()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let store = presenter.store {
                MeetingLiveView(presenter: presenter, store: store, preview: preview)
            }
        }
        .background(GeometryReader { g in Color.clear.preference(key: LiveCardHeightKey.self, value: g.size.height) })
        .onPreferenceChange(LiveCardHeightKey.self) { presenter.cardHeightChanged($0) }
        .scaleEffect(presenter.revealed || reduceMotion ? 1 : 0.96, anchor: presenter.opensBelow ? .top : .bottom)
        .opacity(presenter.revealed ? 1 : 0)
        .animation(reduceMotion ? .easeInOut(duration: 0.16) : .spring(response: 0.32, dampingFraction: 0.9), value: presenter.revealed)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: presenter.opensBelow ? .top : .bottom)
    }
}

/// 面板內容：標題、在場的人、剛剛講到、隨手記、最下面一行小字（草樣第 2 格）。
struct MeetingLiveView: View {
    /// 出圖用：直接畫出「正在改標題」「現在講話的是…打開」這類要點一下才有的狀態。
    struct Preview {
        var editingTitle: String? = nil
        var picking = false
        var addingPerson: String? = nil
        var note = ""
        var pulse = true
    }

    @ObservedObject var presenter: MeetingLivePresenter
    @ObservedObject var store: MeetingLiveStore
    var preview = Preview()
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Field: Hashable { case title, person, pick, note }
    @FocusState private var focus: Field?
    @State private var editingTitle = false
    @State private var titleText = ""
    @State private var addingPerson = false
    @State private var personText = ""
    @State private var picking = false
    @State private var pickText = ""
    @State private var noteText = ""
    @State private var noteStart: LiveClock.Moment?
    @State private var didApplyPreview = false

    static let labelWidth: CGFloat = 52
    /// 在場的人的名字最寬多少（超過就截斷、滑過看完整的）；「某某也在場嗎？」裡的名字更窄，讓問句與按鈕留在同一行。
    static let nameWidth: CGFloat = 220
    static let askNameWidth: CGFloat = 120

    var body: some View {
        let c = MeetingColors(scheme)
        Group {
            if store.phase == .ending {
                ending(c)
            } else {
                card(c)
            }
        }
        .frame(width: MeetingLivePlacement.width, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14).fill(c.page))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(c.dark ? Color.white.opacity(0.14) : Color.black.opacity(0.10), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .foregroundStyle(c.text)
        .tint(c.green)
        .onExitCommand { escape() }
        .onAppear(perform: applyPreview)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.88), value: store.phase)
    }

    private func applyPreview() {
        guard !didApplyPreview else { return }
        didApplyPreview = true
        if let t = preview.editingTitle { editingTitle = true; titleText = t }
        if let p = preview.addingPerson { addingPerson = true; personText = p }
        picking = preview.picking
        noteText = preview.note
        // 面板收著時沒存成的那筆，打開時一樣還回輸入框
        if noteText.isEmpty, let returned = store.returnedNote { noteText = returned; store.returnedNote = nil }
    }

    // MARK: 整張

    private func card(_ c: MeetingColors) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            titleRow(c)
            people(c)
            talk(c)
            notes(c)
            VStack(alignment: .leading, spacing: 6) {
                if let error = store.error {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "exclamationmark.circle").font(.system(size: 11))
                        Text(error).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    }
                    .foregroundStyle(c.dark ? Color(red: 1.0, green: 0.62, blue: 0.55) : Color(red: 0.70, green: 0.20, blue: 0.14))
                    .transition(.opacity)
                }
                if let offer = store.undoOffer {
                    HStack(spacing: 10) {
                        Text(offer).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                        Button("復原") { store.undo() }
                            .buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(c.green)
                            .disabled(!store.canUndo)
                    }
                    .transition(.opacity)
                }
                Text("不填也沒關係。填了，會後的記錄會帶上你的標題、名字和隨手記。")
                    .font(.system(size: 11)).foregroundStyle(c.faint).fixedSize(horizontal: false, vertical: true)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: store.error)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: store.undoOffer)
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
        .background(
            // ⌘Z：面板接著鍵盤時也能復原
            Button("") { store.undo() }.keyboardShortcut("z", modifiers: .command)
                .disabled(!store.canUndo).opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        )
        .disabled(!store.canEdit)
    }

    private func ending(_ c: MeetingColors) -> some View {
        HStack(spacing: 12) {
            VoiceRibbon(active: false, level: 0.35, processing: true, color: c.green).frame(width: 30, height: 24)
            VStack(alignment: .leading, spacing: 3) {
                Text("結束了，正在整理").font(.system(size: 15, weight: .semibold))
                Text(endingDetail).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .accessibilityElement(children: .combine)
    }

    private var endingDetail: String {
        let n = store.snapshot.notes.count
        return n > 0 ? "你記的 \(n) 筆會原樣放進記錄；好了會在右上角說一聲" : "好了會在右上角說一聲"
    }

    // MARK: 標題

    @ViewBuilder private func titleRow(_ c: MeetingColors) -> some View {
        if editingTitle {
            VStack(alignment: .leading, spacing: 4) {
                TextField("會議標題", text: $titleText)
                    .textFieldStyle(.roundedBorder).font(.system(size: 14))
                    .focused($focus, equals: .title)
                    .onSubmit { commitTitle() }
                    .onAppear { if preview.editingTitle == nil { focus = .title } }
                Text("按 Enter 存好，Esc 不改").font(.system(size: 11)).foregroundStyle(c.faint)
            }
        } else {
            Button {
                titleText = store.snapshot.title.text
                editingTitle = true
                presenter.takeKeyboard()
                focus = .title
            } label: {
                HStack(spacing: 8) {
                    Text(store.snapshot.title.text).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    if store.snapshot.title.isDefault {
                        Text("點一下改").font(.system(size: 11)).foregroundStyle(c.faint)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "pencil").font(.system(size: 12)).foregroundStyle(c.faint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("標題：\(store.snapshot.title.text)，點一下改")
        }
    }

    private func commitTitle() {
        store.setTitle(titleText)
        editingTitle = false
        focus = nil
        presenter.returnKeyboard()
    }

    // MARK: 在場的人

    private func people(_ c: MeetingColors) -> some View {
        let colors = Self.colors(store.present)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 0) {
                Text("在場").font(.system(size: 12)).foregroundStyle(c.faint)
                    .frame(width: Self.labelWidth, alignment: .leading).padding(.top, 5)
                WrapRow(spacing: 6, lineSpacing: 6) {
                    ForEach(store.present) { p in presentChip(p, colors[p.id], c) }
                    if let s = store.suggestions.first { suggestionChip(s, more: store.suggestions.count - 1, c) }
                    addChip(c)
                }
            }
            speakingRow(c)
        }
    }

    /// 在場的人的顏色：照會後頁同一套算法（自己深綠、其他人用名字算）。
    static func colors(_ people: [LivePerson]) -> [String: SpeakerColor] {
        let speakers = people.map { p in
            MeetingSpeaker(id: p.id, display: p.name, status: p.isMe ? "me" : "named", name: p.isMe ? nil : p.name,
                           share: 0, track: "", canRemember: false, suggestion: nil)
        }
        return SpeakerPalette.map(speakers).byId
    }

    private func presentChip(_ p: LivePerson, _ color: SpeakerColor?, _ c: MeetingColors) -> some View {
        HStack(spacing: 5) {
            if p.isMe {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
            } else {
                // 深色底上調亮一階，深的顏色（梅紫、石板）才看得到
                Circle().fill(color.map { c.dark ? $0.swatch.lifted(0.35).color : $0.fill } ?? c.faint).frame(width: 7, height: 7)
            }
            Text(p.name).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: Self.nameWidth, alignment: .leading)
        }
        .foregroundStyle(p.isMe ? c.green : c.text)
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(Capsule(style: .circular).fill(p.isMe ? c.greenSoft : (color?.fill ?? c.faint).opacity(c.dark ? 0.22 : 0.13)))
        .accessibilityLabel(p.isMe ? "\(p.name)，自己" : "\(p.name)，在場")
    }

    private func suggestionChip(_ p: LivePerson, more: Int, _ c: MeetingColors) -> some View {
        HStack(spacing: 0) {
            // 名字太長就截斷（滑過看完整名字），「也在場嗎？」跟兩個按鈕一定看得到
            Text(p.name).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: more > 0 ? Self.askNameWidth - 30 : Self.askNameWidth, alignment: .leading)
            Text("也在場嗎？").font(.system(size: 13)).lineLimit(1).fixedSize()
                .padding(.trailing, 6)
            HStack(spacing: 6) {
                Button("是") { store.confirm(p.name) }.buttonStyle(LiveChipButtonStyle(color: c.askText))
                Button("不是") { store.dismiss(p.name) }.buttonStyle(LiveChipButtonStyle(color: c.askText))
                if more > 0 { Text("還有 \(more) 位").font(.system(size: 11)).foregroundStyle(c.askText.opacity(0.7)).fixedSize() }
            }
            .fixedSize()   // 只有名字可以被壓窄，按鈕一定完整
        }
        .foregroundStyle(c.askText)
        .padding(.leading, 10).padding(.trailing, 4).padding(.vertical, 2)
        .background(Capsule(style: .circular).fill(c.askBackground))
    }

    @ViewBuilder private func addChip(_ c: MeetingColors) -> some View {
        if addingPerson {
            TextField("名字", text: $personText)
                .textFieldStyle(.plain).font(.system(size: 13)).frame(width: 96)
                .focused($focus, equals: .person)
                .onSubmit {
                    store.addPerson(personText)
                    personText = ""; addingPerson = false; focus = nil
                    presenter.returnKeyboard()
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .overlay(Capsule(style: .circular).strokeBorder(c.green.opacity(0.6), lineWidth: 1))
        } else {
            Button {
                addingPerson = true
                presenter.takeKeyboard()
                focus = .person
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus").font(.system(size: 10, weight: .semibold))
                    Text("加人").font(.system(size: 13))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .overlay(Capsule(style: .circular).strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [3, 2])).foregroundStyle(c.faint))
                .contentShape(Capsule(style: .circular))
            }
            .buttonStyle(.plain)
        }
    }

    /// 「現在講話的是…」：按了出現在場的人可以點，也可以當場打一個新名字。
    @ViewBuilder private func speakingRow(_ c: MeetingColors) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Color.clear.frame(width: Self.labelWidth, height: 1)
            if picking {
                VStack(alignment: .leading, spacing: 6) {
                    Text("現在講話的是：").font(.system(size: 12)).foregroundStyle(.secondary)
                    WrapRow(spacing: 6, lineSpacing: 6) {
                        ForEach(store.present) { p in
                            Button { pick(p.name) } label: {
                                Text(p.name).lineLimit(1).truncationMode(.tail).frame(maxWidth: Self.nameWidth)
                            }
                            .buttonStyle(LiveChipButtonStyle(color: c.green, filled: true))
                        }
                        TextField("打一個名字", text: $pickText)
                            .textFieldStyle(.plain).font(.system(size: 13)).frame(width: 90)
                            .focused($focus, equals: .pick)
                            .onSubmit { pick(pickText) }
                            .padding(.horizontal, 10).padding(.vertical, 3)
                            .overlay(Capsule(style: .circular).strokeBorder(c.line, lineWidth: 1))
                            .simultaneousGesture(TapGesture().onEnded { presenter.takeKeyboard() })
                        Button("取消") { picking = false; pickText = "" }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 4)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(c.track))
            } else {
                Button { picking = true } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "hand.point.up.left").font(.system(size: 11))
                        Text("現在講話的是…").font(.system(size: 12))
                    }
                    .foregroundStyle(c.green)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func pick(_ name: String) {
        let who = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !who.isEmpty else { return }
        store.mark(who)
        picking = false; pickText = ""
        if focus == .pick { focus = nil; presenter.returnKeyboard() }
    }

    // MARK: 剛剛講到

    private func talk(_ c: MeetingColors) -> some View {
        let s = store.snapshot
        return VStack(alignment: .leading, spacing: 6) {
            Text("剛剛講到").font(.system(size: 12)).foregroundStyle(c.faint)
            if !s.lines.isEmpty || s.now != nil {
                LiveBoundedScroll(maxHeight: min(176, presenter.maxCardHeight * 0.34), bottomID: "now", trigger: s.lines.last?.id ?? "") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(s.lines.enumerated()), id: \.element.id) { i, line in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                // 同一分鐘的幾句只在第一句標時間
                                Text(i > 0 && s.lines[i - 1].wallFrom == line.wallFrom ? "" : line.wallFrom)
                                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(c.faint)
                                    .frame(width: Self.labelWidth, alignment: .leading)
                                Text(line.skipped ? "（這段沒跟上，結束後補）" : line.text)
                                    .font(.system(size: 13)).foregroundStyle(line.skipped ? c.faint : c.text)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if let now = s.now {
                            HStack(alignment: .top, spacing: 0) {
                                LiveDot(pulse: preview.pulse && !reduceMotion)
                                    .frame(width: Self.labelWidth, height: 17, alignment: .leading)
                                // 即時那一句：淡一階、固定兩行高，更新時不推動上面
                                Text(now.text).font(.system(size: 13)).foregroundStyle(.secondary)
                                    .lineLimit(2).truncationMode(.head)
                                    .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34, alignment: .topLeading)
                                    .transaction { $0.animation = nil }
                                    .accessibilityLabel("正在講：\(now.text)")
                            }
                            .id("now")
                        } else {
                            Color.clear.frame(height: 0).id("now")
                        }
                    }
                }
            }
            if let line = store.statusLine {
                Text(line).font(.system(size: 12)).foregroundStyle(c.faint).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 隨手記

    private func notes(_ c: MeetingColors) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if !store.snapshot.notes.isEmpty {
                Text("隨手記").font(.system(size: 12)).foregroundStyle(c.faint)
                LiveBoundedScroll(maxHeight: 104, bottomID: store.snapshot.notes.last?.id, trigger: store.snapshot.notes.last?.id ?? "") {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(store.snapshot.notes) { note in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text(note.wall).font(.system(size: 12).monospacedDigit()).foregroundStyle(c.faint)
                                    .frame(width: Self.labelWidth, alignment: .leading)
                                Text(note.text).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 6)
                                Button { store.removeNote(note.id) } label: {
                                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(c.faint)
                                        .frame(width: 18, height: 18).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("拿掉「\(note.text)」")
                            }
                            .id(note.id)
                        }
                    }
                }
            }
            TextField("隨手記幾個字", text: $noteText)
                .textFieldStyle(.roundedBorder).font(.system(size: 13))
                .focused($focus, equals: .note)
                .onChange(of: noteText) { old, new in
                    // 時間取開始打字那一刻
                    if old.isEmpty && !new.isEmpty && noteStart == nil { noteStart = store.clock() }
                    if new.isEmpty { noteStart = nil }
                }
                .onChange(of: store.returnedNote) { _, returned in
                    // 沒存成的那筆還回來（輸入框空著才放，不蓋掉正在打的字）
                    guard let returned else { return }
                    if noteText.isEmpty { noteText = returned }
                    store.returnedNote = nil
                }
                .onSubmit {
                    store.addNote(noteText, startedTyping: noteStart)
                    noteText = ""; noteStart = nil
                    focus = nil
                    presenter.returnKeyboard()
                }
                .accessibilityLabel("隨手記")
        }
    }

    // MARK: Esc

    private func escape() {
        if editingTitle { editingTitle = false; focus = nil; presenter.returnKeyboard(); return }
        if addingPerson { addingPerson = false; personText = ""; focus = nil; presenter.returnKeyboard(); return }
        if picking { picking = false; pickText = ""; if focus == .pick { focus = nil; presenter.returnKeyboard() }; return }
        presenter.escape()
    }
}

/// 即時那一句前面的小圓點：錄音中慢慢閃（減少動態效果時不閃）。
private struct LiveDot: View {
    let pulse: Bool
    @State private var dim = false
    var body: some View {
        Circle().fill(Color(red: 0.84, green: 0.33, blue: 0.27)).frame(width: 7, height: 7)
            .opacity(dim ? 0.3 : 1)
            .padding(.top, 5)
            .onAppear {
                guard pulse else { return }
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityHidden(true)
    }
}

/// 小膠囊按鈕（「是」「不是」、點名時的人名）。
private struct LiveChipButtonStyle: ButtonStyle {
    let color: Color
    var filled = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(color)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(Capsule(style: .circular).fill(color.opacity(configuration.isPressed ? 0.22 : (filled ? 0.10 : 0.0))))
            .overlay(Capsule(style: .circular).strokeBorder(color.opacity(0.45), lineWidth: 1))
            .contentShape(Capsule(style: .circular))
    }
}

/// 內容多少就多高，超過上限才捲；有新東西就捲到最下面。
private struct LiveBoundedScroll<Content: View>: View {
    let maxHeight: CGFloat
    let bottomID: String?
    let trigger: String
    @ViewBuilder let content: Content
    @State private var height: CGFloat = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                content.background(GeometryReader { g in Color.clear.preference(key: LiveScrollHeightKey.self, value: g.size.height) })
            }
            .scrollIndicators(height > maxHeight ? .automatic : .never)
            .frame(height: min(max(height, 1), maxHeight))
            .onPreferenceChange(LiveScrollHeightKey.self) { height = $0 }
            .onAppear { if let bottomID { proxy.scrollTo(bottomID, anchor: .bottom) } }
            .onChange(of: trigger) { _, _ in
                guard let bottomID else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
            .onChange(of: height) { _, _ in if let bottomID { proxy.scrollTo(bottomID, anchor: .bottom) } }
        }
    }
}
