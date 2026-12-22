import AppKit
import Carbon

struct DictationShortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32
    /// 🌐／fn 單鍵：點一下開始、再點一下結束；按住說完放開也會結束。
    var functionKey: Bool

    init(keyCode: UInt32, modifiers: UInt32, functionKey: Bool = false) {
        self.keyCode = keyCode; self.modifiers = modifiers; self.functionKey = functionKey
    }
    private enum CodingKeys: String, CodingKey { case keyCode, modifiers, functionKey }
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        keyCode = try container.decode(UInt32.self, forKey: .keyCode)
        modifiers = try container.decode(UInt32.self, forKey: .modifiers)
        functionKey = try container.decodeIfPresent(Bool.self, forKey: .functionKey) ?? false
    }

    static let functionKeyCode = UInt32(kVK_Function)
    static let fn = Self(keyCode: functionKeyCode, modifiers: 0, functionKey: true)
    static let combo = Self(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey))
    /// 預設跟 Typeless 一樣用 fn 鍵，換過來不用重學。
    static let standard = fn
    static let preferenceKey = "dictationShortcut.v1"
    static let modifierKeys: [(String, UInt32)] = [("⌃", UInt32(controlKey)), ("⌥", UInt32(optionKey)), ("⇧", UInt32(shiftKey)), ("⌘", UInt32(cmdKey))]
    static let keys: [(String, UInt32)] = [
        ("空白鍵", 49), ("A", 0), ("B", 11), ("C", 8), ("D", 2), ("E", 14), ("F", 3),
        ("G", 5), ("H", 4), ("I", 34), ("J", 38), ("K", 40), ("L", 37), ("M", 46),
        ("N", 45), ("O", 31), ("P", 35), ("Q", 12), ("R", 15), ("S", 1), ("T", 17),
        ("U", 32), ("V", 9), ("W", 13), ("X", 7), ("Y", 16), ("Z", 6),
        ("F1", 122), ("F2", 120), ("F3", 99), ("F4", 118), ("F5", 96), ("F6", 97),
        ("F7", 98), ("F8", 100), ("F9", 101), ("F10", 109), ("F11", 103), ("F12", 111)
    ]
    var keyLabel: String { functionKey ? "fn" : Self.keys.first(where: { $0.1 == keyCode })?.0 ?? "未知按鍵" }
    var keyCaps: [String] { functionKey ? ["🌐 fn"] : Self.modifierKeys.filter { modifiers & $0.1 != 0 }.map(\.0) + [keyLabel] }
    var label: String { keyCaps.joined(separator: " ") }
    /// 翻譯模式：組合鍵多按 ⇧；fn 模式是按住 fn 再點 ⇧。
    var translateLabel: String { functionKey ? "fn ＋ ⇧" : (Self.modifierKeys.filter { (modifiers | UInt32(shiftKey)) & $0.1 != 0 }.map(\.0) + [keyLabel]).joined(separator: " ") }
    /// 問答模式：組合鍵多按 ⌘；fn 模式是按住 fn 再點空白鍵。
    var askLabel: String { functionKey ? "fn ＋ 空白鍵" : (Self.modifierKeys.filter { (modifiers | UInt32(cmdKey)) & $0.1 != 0 }.map(\.0) + [keyLabel]).joined(separator: " ") }
    /// 整理口述：fn 模式是 fn 和 ⌥ 一起點一下；組合鍵預設已經用了 ⌥，不另配，從選單列啟動。
    var rewriteLabel: String { functionKey ? "fn ＋ ⌥" : "選單列的整理口述" }
    /// 會議錄音：fn 模式是連按兩下右 ⌘（跟 fn 用同一個按鍵監聽，不多要權限）；組合鍵模式沒有按鍵監聽，從選單列開始與結束。
    var meetingLabel: String { functionKey ? "連按兩下右 ⌘" : "" }
    var withShift: Self { Self(keyCode: keyCode, modifiers: modifiers | UInt32(shiftKey)) }
    var withCommand: Self { Self(keyCode: keyCode, modifiers: modifiers | UInt32(cmdKey)) }
    var validationError: String? {
        if functionKey {
            return keyCode == Self.functionKeyCode && modifiers == 0 ? nil : "fn 單鍵不再搭配其他按鍵。"
        }
        let allowed = Self.modifierKeys.reduce(UInt32(0)) { $0 | $1.1 }
        guard Self.keys.contains(where: { $0.1 == keyCode }), modifiers & ~allowed == 0 else { return "這組按鍵目前不支援。" }
        guard modifiers & UInt32(controlKey | optionKey | cmdKey) != 0 else { return "請搭配 Control、Option 或 Command，避免平常打字就開始錄音。" }
        if modifiers == UInt32(cmdKey) || (keyCode == UInt32(kVK_Space) && [UInt32(controlKey), UInt32(cmdKey | shiftKey)].contains(modifiers)) {
            return "這組常用於系統或編輯操作，請多搭配一個修飾鍵。"
        }
        return nil
    }
    static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: preferenceKey), let value = try? JSONDecoder().decode(Self.self, from: data), value.validationError == nil else { return .standard }
        return value
    }
    func save(to defaults: UserDefaults) { if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.preferenceKey) } }
}

/// fn 鍵的手勢：點一下＝開始或結束；按住說完放開＝結束。
/// 按著 fn 同時按別的鍵，是系統組合鍵，不是口述。純狀態機，方便測試。
struct FunctionKeyGesture {
    enum Decision: Equatable { case none, start, stop, cancelStart, startTranslate, startAsk, startRewrite, switchTranslate, switchAsk, switchRewrite }
    static let startDelay: TimeInterval = 0.12
    static let holdThreshold: TimeInterval = 0.35
    static let comboWindow: TimeInterval = 0.6
    /// 按下 fn 後這段時間內點了模式鍵，算「同時點兩個鍵」：這次口述免按住，放開不結束，再點一下 fn 才結束。
    /// 兩個鍵很難真的同時落下，實際上常常差 0.2 秒以上，所以比啟動延遲寬很多。
    static let chordWindow: TimeInterval = 0.6
    private(set) var pressedAt: TimeInterval?
    private var pendingStart = false
    private var pendingStop = false
    private var startedByThisPress = false
    private var handsFree = false

    mutating func press(at time: TimeInterval, recording: Bool) -> Decision {
        pressedAt = time; startedByThisPress = false; handsFree = false
        pendingStart = !recording; pendingStop = recording
        return .none
    }
    /// 按下後等了 startDelay 都沒有其他鍵，就是要口述。
    mutating func delayElapsed() -> Decision {
        guard pendingStart, pressedAt != nil else { return .none }
        pendingStart = false; startedByThisPress = true
        return .start
    }
    /// 按著 fn 再點 ⇧、⌥ 或空白鍵：還沒開始就以該模式開始；已經在錄了就把這次口述改成該模式，
    /// 這下 fn 只算修飾鍵，放開不會結束。例外只有一種：按住 fn 說了一陣子（超過 chordWindow）才點模式鍵，
    /// 那是按住說話途中改模式，放開仍然結束。
    mutating func modeKey(_ decision: Decision, at time: TimeInterval) -> Decision {
        guard let started = pressedAt else { return .none }
        if time - started <= Self.chordWindow { handsFree = true }
        if pendingStart {
            pendingStart = false; startedByThisPress = true
            return decision
        }
        pendingStop = false
        switch decision {
        case .startTranslate: return .switchTranslate
        case .startAsk: return .switchAsk
        case .startRewrite: return .switchRewrite
        default: return .none
        }
    }
    mutating func release(at time: TimeInterval, recording: Bool) -> Decision {
        guard let started = pressedAt else { return .none }
        pressedAt = nil
        defer { pendingStart = false; pendingStop = false; startedByThisPress = false; handsFree = false }
        if pendingStop { return .stop }
        if pendingStart { return .start }
        if startedByThisPress && recording && !handsFree && time - started >= Self.holdThreshold { return .stop }
        return .none
    }
    mutating func interrupt(at time: TimeInterval, recording: Bool) -> Decision {
        guard let started = pressedAt else { return .none }
        pendingStop = false
        if pendingStart { pendingStart = false; return .none }
        if startedByThisPress && recording && time - started < Self.comboWindow { startedByThisPress = false; return .cancelStart }
        return .none
    }
}

/// 會議錄音的手勢：連按兩下右邊的 ⌘。跟 fn 完全無關：fn 的事件只交給口述的 FunctionKeyGesture，
/// 這裡只看右 ⌘ 的按下／放開，以及「有沒有別的鍵」。純狀態機，判定參數都在這裡。
///
/// 算一次「連按兩下」要全部成立：
/// 1. 兩下都是右 ⌘（keyCode 54）；左 ⌘ 算別的鍵。
/// 2. 每一下按下到放開不超過 maxTap（按住右 ⌘ 不放、用右 ⌘ 配其他鍵（⌘C、⌘V、⌘Tab⋯）都不算）。
/// 3. 第二下按下距第一下按下不超過 maxInterval（跟 macOS 預設的「按兩下」間隔一樣）。
/// 4. 兩下的期間與中間沒有任何其他鍵：字母、數字、空白、其他修飾鍵（含左 ⌘、⌥、⌃、⇧、fn）；
///    右 ⌘ 按下時其他修飾鍵已經按著也不算。
/// 切換發生在第二下放開時。切換後 cooldown 秒內、或跟上一下間隔不超過 maxInterval 的連續右 ⌘（三連按、四連按），
/// 全部吃掉，不會變成「開了又關」。
struct RightCommandDoubleTap {
    static let maxTap: TimeInterval = 0.30
    static let maxInterval: TimeInterval = 0.50
    static let cooldown: TimeInterval = 1.5

    /// 這一下右 ⌘ 按下的時間（還沒放開）。
    private var downAt: TimeInterval?
    /// 這一下按下時沒有其他修飾鍵、按著期間也沒有其他鍵。
    private var downClean = false
    /// 這一下是第二下（跟前一個乾淨的一下接得上）。
    private var downIsSecond = false
    /// 前一個乾淨、夠短的一下是什麼時候按下的（等第二下）。
    private var firstDownAt: TimeInterval?
    private var lastToggleAt: TimeInterval?
    /// 切換後還在吃掉多按的：上一下右 ⌘ 按下的時間。
    private var burstLastDown: TimeInterval?
    private var downAbsorbed = false

    /// 右 ⌘ 按下。othersHeld：按下那一刻有沒有其他修飾鍵按著（含 fn）。
    mutating func press(at time: TimeInterval, othersHeld: Bool) {
        // 切換後的多按：冷卻期內，或跟上一下接得很緊，一律吃掉。
        if let toggled = lastToggleAt, let last = burstLastDown,
           time - toggled < Self.cooldown || time - last <= Self.maxInterval {
            burstLastDown = time
            downAt = time; downClean = false; downIsSecond = false; downAbsorbed = true
            return
        }
        burstLastDown = nil; downAbsorbed = false
        downAt = time
        downClean = !othersHeld
        if let first = firstDownAt, downClean, time - first <= Self.maxInterval {
            downIsSecond = true
        } else {
            downIsSecond = false
            firstDownAt = nil
        }
    }

    /// 右 ⌘ 放開。回傳 true＝切換會議錄音。
    mutating func release(at time: TimeInterval) -> Bool {
        guard let down = downAt else { return false }
        downAt = nil
        if downAbsorbed { downAbsorbed = false; return false }
        let tap = downClean && time - down <= Self.maxTap
        guard tap else { firstDownAt = nil; downIsSecond = false; return false }
        if downIsSecond {
            downIsSecond = false; firstDownAt = nil
            lastToggleAt = time; burstLastDown = down
            return true
        }
        firstDownAt = down
        return false
    }

    /// 右 ⌘ 以外的任何鍵（含修飾鍵、fn）。正在等的第二下作廢，按著的這一下也不算。
    mutating func otherKey() {
        firstDownAt = nil; downIsSecond = false
        if downAt != nil { downClean = false }
    }
}

@MainActor
protocol FunctionKeyMonitoring: AnyObject {
    var onPress: (() -> Void)? { get set }
    var onRelease: (() -> Void)? { get set }
    var onInterrupt: (() -> Void)? { get set }
    var onShift: (() -> Void)? { get set }
    var onSpace: (() -> Void)? { get set }
    var onOption: (() -> Void)? { get set }
    /// 右 ⌘ 按下（true）或放開（false）、事件時間（秒，開機起算）、按下時有沒有其他修飾鍵按著；事件照常放行。
    var onRightCommand: ((Bool, TimeInterval, Bool) -> Void)? { get set }
    /// 右 ⌘ 以外的任何按鍵或修飾鍵（含 fn、左 ⌘、⌥、⌃）有動靜；只給會議錄音的連按判斷看，事件照常放行。
    var onOtherKey: (() -> Void)? { get set }
    var active: Bool { get }
    func start() -> Bool
    func stop()
}

/// 攔截 fn（🌐）鍵本身，系統的表情符號或輸入法切換就不會跟著跳出來。
/// 其他按鍵一律原樣放行；按著 fn 的方向鍵、亮度鍵都照常。
@MainActor
final class FunctionKeyEventTap: FunctionKeyMonitoring {
    static let globeKeyCode: Int64 = 179
    /// 系統的「右 ⌘ 按著」位元（IOKit 的 NX_DEVICERCMDKEYMASK）與左 ⌘ 的位元。
    static let rightCommandBit: UInt64 = 0x10
    static let leftCommandBit: UInt64 = 0x08
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var pressed = false
    var onPress: (() -> Void)?
    var onRelease: (() -> Void)?
    var onInterrupt: (() -> Void)?
    var onShift: (() -> Void)?
    var onSpace: (() -> Void)?
    var onOption: (() -> Void)?
    var onRightCommand: ((Bool, TimeInterval, Bool) -> Void)?
    var onOtherKey: (() -> Void)?
    /// 事件沒帶時間時用的時鐘（合成的事件時間是 0）；測試可以換掉。
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var active: Bool { tap != nil }

    func start() -> Bool {
        if tap != nil { return true }
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask), callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<FunctionKeyEventTap>.fromOpaque(info).takeUnretainedValue()
                return MainActor.assumeIsolated { monitor.handle(type, event) }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        tap = port; source = runLoopSource
        return true
    }

    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil; pressed = false
    }

    /// 不設成 private：測試直接餵合成的 CGEvent 進來，不必真的裝事件攔截。
    func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        case .flagsChanged:
            if keyCode == Int64(kVK_Function) {
                onOtherKey?()
                let down = event.flags.contains(.maskSecondaryFn)
                if down && !pressed { pressed = true; onPress?() }
                else if !down && pressed { pressed = false; onRelease?() }
                return nil
            }
            if keyCode == Int64(kVK_RightCommand) { rightCommand(event) } else { onOtherKey?() }
            if pressed, (keyCode == Int64(kVK_Shift) || keyCode == Int64(kVK_RightShift)), event.flags.contains(.maskShift) {
                onShift?()
            }
            if pressed, (keyCode == Int64(kVK_Option) || keyCode == Int64(kVK_RightOption)), event.flags.contains(.maskAlternate) {
                onOption?()
            }
            return pass
        case .keyDown:
            onOtherKey?()
            if keyCode == Self.globeKeyCode { return nil }
            if pressed {
                if keyCode == Int64(kVK_Space) { onSpace?(); return nil }
                onInterrupt?()
            }
            return pass
        case .keyUp:
            if keyCode == Self.globeKeyCode { return nil }
            if pressed && keyCode == Int64(kVK_Space) { return nil }
            return pass
        default:
            return pass
        }
    }

    /// 右 ⌘ 的按下／放開交給會議錄音的連按判斷。只讀事件，不改、不吞。
    private func rightCommand(_ event: CGEvent) {
        let raw = event.flags.rawValue
        let right = raw & Self.rightCommandBit != 0, left = raw & Self.leftCommandBit != 0
        // 有左右位元就看右邊那一位（左 ⌘ 按著時放開右 ⌘，⌘ 旗標還在）；沒有位元的鍵盤才看 ⌘ 旗標。
        let down = (right || left) ? right : event.flags.contains(.maskCommand)
        let others = left || pressed || !event.flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]).isEmpty
        onRightCommand?(down, eventTime(event), others)
    }

    /// 用事件本身的時間，不用處理當下的時間：主執行緒忙的時候事件會堆著一起進來，量到的間隔會失真。
    private func eventTime(_ event: CGEvent) -> TimeInterval {
        let now = clock()
        guard event.timestamp != 0, let seconds = NSEvent(cgEvent: event)?.timestamp, abs(seconds - now) < 5 else { return now }
        return seconds
    }
}

@MainActor
protocol ShortcutRegistering: AnyObject {
    func register(_ value: DictationShortcut, id: UInt32) -> OSStatus
    func unregister(id: UInt32)
}

@MainActor
private final class CarbonShortcutRegistrar: ShortcutRegistering {
    private var handles: [UInt32: EventHotKeyRef] = [:]
    deinit { for handle in handles.values { UnregisterEventHotKey(handle) } }
    func register(_ value: DictationShortcut, id: UInt32) -> OSStatus {
        var handle: EventHotKeyRef?
        let status = RegisterEventHotKey(value.keyCode, value.modifiers, EventHotKeyID(signature: 0x4F564F49, id: id), GetApplicationEventTarget(), 0, &handle)
        if status == noErr, let handle { handles[id] = handle }
        return status
    }
    func unregister(id: UInt32) { if let handle = handles.removeValue(forKey: id) { UnregisterEventHotKey(handle) } }
}

@MainActor
final class GlobalShortcut {
    private let registrar: ShortcutRegistering
    private let functionKeys: FunctionKeyMonitoring
    private var handler: EventHandlerRef?
    /// 同一個 App 可以有好幾組快捷鍵，編號必須全域唯一，事件才不會互相誤觸。
    private static var nextID: UInt32 = 1
    private var activeID: UInt32?
    private(set) var configuration: DictationShortcut?
    /// 組合鍵按下：切換開始／結束。
    var action: (() -> Void)?
    var functionPress: (() -> Void)?
    var functionRelease: (() -> Void)?
    var functionInterrupt: (() -> Void)?
    var functionShift: (() -> Void)?
    var functionSpace: (() -> Void)?
    var functionOption: (() -> Void)?
    /// 右 ⌘ 按下／放開（會議錄音的連按兩下）；只有 fn 模式有按鍵監聽時才會來。
    var functionRightCommand: ((Bool, TimeInterval, Bool) -> Void)?
    var functionOtherKey: (() -> Void)?
    var registered: Bool { activeID != nil || (configuration?.functionKey == true && functionKeys.active) }
    init(registrar: ShortcutRegistering? = nil, functionKeys: FunctionKeyMonitoring? = nil) {
        self.registrar = registrar ?? CarbonShortcutRegistrar()
        self.functionKeys = functionKeys ?? FunctionKeyEventTap()
        self.functionKeys.onPress = { [weak self] in self?.functionPress?() }
        self.functionKeys.onRelease = { [weak self] in self?.functionRelease?() }
        self.functionKeys.onInterrupt = { [weak self] in self?.functionInterrupt?() }
        self.functionKeys.onShift = { [weak self] in self?.functionShift?() }
        self.functionKeys.onSpace = { [weak self] in self?.functionSpace?() }
        self.functionKeys.onOption = { [weak self] in self?.functionOption?() }
        self.functionKeys.onRightCommand = { [weak self] down, time, others in self?.functionRightCommand?(down, time, others) }
        self.functionKeys.onOtherKey = { [weak self] in self?.functionOtherKey?() }
    }

    /// Reserve the replacement first; a conflict must not disable the working key.
    @discardableResult func register(_ value: DictationShortcut = .standard) -> Bool {
        guard value.validationError == nil else { return false }
        if registered && configuration == value { return true }
        if value.functionKey {
            guard functionKeys.start() else { return false }
            if let old = activeID { registrar.unregister(id: old); activeID = nil }
            configuration = value
            return true
        }
        if handler == nil {
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let context, let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier) == noErr,
                      identifier.signature == 0x4F564F49 else { return OSStatus(eventNotHandledErr) }
                let item = Unmanaged<GlobalShortcut>.fromOpaque(context).takeUnretainedValue()
                let id = identifier.id
                Task { @MainActor in item.dispatch(id: id) }
                return noErr
            }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard status == noErr else { return false }
        }
        let candidateID = Self.nextID; Self.nextID &+= 1
        guard registrar.register(value, id: candidateID) == noErr else { return false }
        let old = activeID
        let wasFunctionKey = configuration?.functionKey == true
        activeID = candidateID; configuration = value
        if let old { registrar.unregister(id: old) }
        if wasFunctionKey { functionKeys.stop() }
        return true
    }
    deinit { if let handler { RemoveEventHandler(handler) } }
    func dispatch(id: UInt32) { if id == activeID { action?() } }
    func stop() {
        if let activeID { registrar.unregister(id: activeID) }
        activeID = nil
        functionKeys.stop()
        configuration = nil
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}
