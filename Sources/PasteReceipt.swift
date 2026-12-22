import AppKit

struct PasteExpectation {
    let before: String
    let selection: NSRange

    var isValid: Bool {
        selection.location != NSNotFound && selection.location >= 0 && selection.length >= 0 &&
        selection.location <= (before as NSString).length &&
        selection.length <= (before as NSString).length - selection.location
    }
    func inserting(_ text: String) -> String? {
        guard isValid else { return nil }
        return (before as NSString).replacingCharacters(in: selection, with: text)
    }
    /// 游標處原本選取的文字；沒有選取時是空字串。
    var selectedText: String {
        guard isValid else { return "" }
        return (before as NSString).substring(with: selection)
    }
}

/// 網頁型的輸入框（Claude、Notion、瀏覽器）讀回的文字，常把兩個換行寫成一個、
/// 或在結尾多補一個換行。貼入的內容完整出現、欄位也確實變了，就是貼入成功；
/// 不因為換行表示法不同而假報「尚未確認」。
enum PasteReadback {
    enum Match: Int { case none = 0, exact = 1, normalized = 2 }

    static func normalized(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        var pendingBreak = false, pendingSpace = false
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar.value {
            case 0x200B, 0xFEFF, 0xFFFC, 0x200C, 0x200D: continue
            case 0x0A, 0x0D, 0x2028, 0x2029: pendingBreak = true; pendingSpace = false
            case 0x20, 0x09, 0xA0, 0x3000: if !pendingBreak { pendingSpace = true }
            default:
                if pendingBreak { scalars.append("\n") } else if pendingSpace { scalars.append(" ") }
                pendingBreak = false; pendingSpace = false
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }

    static func occurrences(of needle: String, in haystack: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var search = haystack.startIndex
        while let range = haystack.range(of: needle, range: search..<haystack.endIndex) {
            count += 1; search = range.upperBound
        }
        return count
    }

    static func match(expected: String, observed: String?, before: String, inserted: String) -> Match {
        guard let observed else { return .none }
        if observed == expected { return .exact }
        guard observed != before else { return .none }
        let needle = normalized(inserted)
        guard !needle.isEmpty else { return .none }
        // 貼入後出現的次數要比貼入前多，欄位裡本來就有同一段時不算。
        return occurrences(of: needle, in: normalized(observed)) > occurrences(of: needle, in: normalized(before)) ? .normalized : .none
    }

    /// 在欄位實際的文字裡找出貼入的那一段（容忍空白與換行的差異），
    /// 回傳它在 UTF-16 上的位置，之後的修改觀察就用欄位自己的寫法當基準。
    static func locate(_ inserted: String, in observed: String, from start: Int) -> NSRange? {
        let text = Array(observed.utf16), target = Array(normalized(inserted).utf16)
        guard !target.isEmpty, start >= 0, start <= text.count else { return nil }
        func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 || unit == 0xA0 || unit == 0x3000 }
        func isBreak(_ unit: UInt16) -> Bool { unit == 0x0A || unit == 0x0D || unit == 0x2028 || unit == 0x2029 }
        func isInvisible(_ unit: UInt16) -> Bool { unit == 0x200B || unit == 0xFEFF || unit == 0xFFFC || unit == 0x200C || unit == 0x200D }
        var begin = start
        while begin < text.count {
            var i = begin, j = 0
            var matched = true
            while j < target.count {
                guard i < text.count else { matched = false; break }
                if isInvisible(text[i]) { i += 1; continue }
                let want = target[j]
                if want == 0x0A {
                    guard isBreak(text[i]) || isSpace(text[i]) else { matched = false; break }
                    var sawBreak = false
                    while i < text.count, isBreak(text[i]) || isSpace(text[i]) || isInvisible(text[i]) { if isBreak(text[i]) { sawBreak = true }; i += 1 }
                    guard sawBreak else { matched = false; break }
                    j += 1
                } else if want == 0x20 {
                    guard isSpace(text[i]) else { matched = false; break }
                    while i < text.count, isSpace(text[i]) || isInvisible(text[i]) { i += 1 }
                    j += 1
                } else {
                    guard text[i] == want else { matched = false; break }
                    i += 1; j += 1
                }
            }
            if matched { return NSRange(location: begin, length: i - begin) }
            begin += 1
        }
        return nil
    }
}

@MainActor
final class ClipboardLease {
    private let board: NSPasteboard
    private let saved: [[NSPasteboard.PasteboardType: Data]]
    private let count: Int

    init(text: String, board: NSPasteboard = .general) {
        self.board = board
        saved = board.pasteboardItems?.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        } ?? []
        board.clearContents(); board.setString(text, forType: .string)
        count = board.changeCount
    }

    var stillOwned: Bool { board.changeCount == count }

    // Only call after the destination acknowledges the inserted value.
    @discardableResult func restoreAfterAcknowledgement() -> Bool {
        guard stillOwned else { return false }
        board.clearContents()
        let items = saved.map { values in
            let item = NSPasteboardItem()
            values.forEach { item.setData($0.value, forType: $0.key) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
        return true
    }
}

/// Retain a complete readback even if a chat field is cleared immediately
/// afterwards. A cleared field, key event, or partial match is never a receipt.
/// 給了 before／inserted 時，也接受只有換行寫法不同的完整貼入。
struct ExactPasteReceipt {
    let expected: String
    private let before: String?
    private let inserted: String?
    private var deadline: TimeInterval?
    private var stopped = false
    private(set) var acknowledged = false
    private(set) var match: PasteReadback.Match = .none
    private(set) var source = 0 // 1: polling; 2: AX value change

    init(expected: String, before: String? = nil, inserted: String? = nil) {
        self.expected = expected; self.before = before; self.inserted = inserted
    }

    mutating func arm(at time: TimeInterval, timeout: TimeInterval = 1.5) {
        guard deadline == nil, !stopped else { return }
        deadline = time + timeout
    }

    func canSample(at time: TimeInterval) -> Bool {
        guard let deadline else { return false }
        return !stopped && !acknowledged && time < deadline
    }

    mutating func observe(_ text: String?, at time: TimeInterval, source: Int) {
        guard canSample(at: time) else { return }
        let result: PasteReadback.Match
        if let before, let inserted {
            result = PasteReadback.match(expected: expected, observed: text, before: before, inserted: inserted)
        } else {
            result = text == expected ? .exact : .none
        }
        guard result != .none else { return }
        acknowledged = true; match = result; self.source = source
    }

    mutating func stop() { stopped = true }
}

/// Observe only the captured field, only for the duration of one paste.
/// Hosts without AX value notifications still use the bounded polling path.
@MainActor
final class PasteValueObserver {
    private var observer: AXObserver?
    private var field: AXUIElement?
    private var changed: (() -> Void)?

    func start(pid: pid_t, field: AXUIElement, changed: @escaping () -> Void) -> Bool {
        stop()
        var observer: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<PasteValueObserver>.fromOpaque(context).takeUnretainedValue().changed?()
            }
        }, &observer) == .success, let observer else { return false }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard AXObserverAddNotification(observer, field, kAXValueChangedNotification as CFString, context) == .success
        else { return false }
        self.observer = observer; self.field = field; self.changed = changed
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return true
    }

    func stop() {
        changed = nil
        if let observer {
            if let field { AXObserverRemoveNotification(observer, field, kAXValueChangedNotification as CFString) }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil; field = nil
    }
}
