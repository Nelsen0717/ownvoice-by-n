import AppKit

struct AutomaticTerm: Identifiable {
    var id: String { before + "→" + after + "|" + leftContext + "|" + rightContext + "|\(sentenceStart)|\(sentenceEnd)" }
    let before: String
    let after: String
    let state: String
    let contextual: Bool
    let leftContext: String
    let rightContext: String
    let sentenceStart: Bool
    let sentenceEnd: Bool
    init?(_ row: [String: Any]) {
        guard let before = row["before"] as? String, let after = row["after"] as? String else { return nil }
        self.before = before; self.after = after; state = row["state"] as? String ?? "candidate"
        contextual = row["kind"] as? String == "contextual_wording"
        leftContext = row["left_context"] as? String ?? ""
        rightContext = row["right_context"] as? String ?? ""
        sentenceStart = row["sentence_start"] as? Bool ?? false
        sentenceEnd = row["sentence_end"] as? Bool ?? false
    }
}

/// One learned word the engine applied to this dictation, with the edits it came from.
struct AppliedLearnedTerm: Equatable {
    let after: String
    let sessionIDs: [String]
    static func from(_ value: Any?) -> [AppliedLearnedTerm] {
        (value as? [[String: Any]] ?? []).compactMap { row in
            guard row["source"] as? String == "observed_dictation_edit", let after = row["after"] as? String,
                  let ids = row["session_ids"] as? [String], !ids.isEmpty else { return nil }
            return AppliedLearnedTerm(after: after, sessionIDs: ids)
        }
    }
}

struct AutomaticEdit: Identifiable {
    let id: String
    let before: String
    let after: String
    let app: String
    let terms: [AutomaticTerm]
    init?(_ row: [String: Any]) {
        guard let id = row["id"] as? String, let before = row["before"] as? String,
              let after = row["after"] as? String else { return nil }
        self.id = id; self.before = before; self.after = after
        app = row["app"] as? String ?? "原聲"
        terms = (row["terms"] as? [[String: Any]] ?? []).compactMap(AutomaticTerm.init)
    }
}

/// The surrounding document stays in memory, never in an edit-learning request.
/// If a change cannot be confined to this passage, we stop observing it.
struct PassageAnchor {
    let prefix: String
    let suffix: String
    let original: String

    init?(expectation: PasteExpectation, inserted: String) {
        guard expectation.isValid, !inserted.isEmpty, inserted.count <= 4_000,
              expectation.before.utf16.count <= 128_000 else { return nil }
        let before = expectation.before as NSString
        prefix = before.substring(to: expectation.selection.location)
        suffix = before.substring(from: expectation.selection.location + expectation.selection.length)
        original = inserted
    }

    func passage(in value: String) -> String? {
        let text = value as NSString
        let left = (prefix as NSString).length, right = (suffix as NSString).length
        guard text.length >= left + right, value.hasPrefix(prefix), value.hasSuffix(suffix),
              text.length <= 152_000 else { return nil }
        let passage = text.substring(with: NSRange(location: left, length: text.length - left - right))
        guard passage.count <= 4_000 else { return nil }
        if passage == original { return passage }
        // Several short replacements are fine (each one is judged separately by
        // the engine). Appends, deletions at the edges, whole rewrites and an
        // edit plus a new paragraph must never enter the learning store.
        let old = Array(original), new = Array(passage)
        guard let hunks = PassageAnchor.shortReplacements(old, new) else { return nil }
        for (removed, inserted) in hunks {
            if removed.isEmpty, inserted.lowerBound == 0 || inserted.upperBound == new.count { return nil }
            if inserted.isEmpty, removed.lowerBound == 0 || removed.upperBound == old.count { return nil }
            // With no trailing anchor, edits touching the final character cannot be
            // distinguished from starting a new passage. Fail closed at that edge.
            if suffix.isEmpty && (removed.upperBound == old.count || inserted.upperBound == new.count) { return nil }
            if old[removed].contains(where: { $0.isNewline }) || new[inserted].contains(where: { $0.isNewline }) { return nil }
        }
        return passage
    }

    /// Aligns two texts as a few short replacements, or nil when they are not.
    /// Bounded work per difference (no full-paragraph diff on the main thread):
    /// after each mismatch it looks at most 12 characters ahead on either side
    /// for 4 identical characters (or an identical ending) to resume.
    static func shortReplacements(_ old: [Character], _ new: [Character],
                                  window: Int = 12, maximumHunks: Int = 8, maximumChanged: Int = 80) -> [(Range<Int>, Range<Int>)]? {
        var hunks: [(Range<Int>, Range<Int>)] = []
        var i = 0, j = 0, changed = 0
        func resumes(_ a: Int, _ b: Int) -> Bool {
            let restOld = old.count - a, restNew = new.count - b
            if restOld < 4 || restNew < 4 { return restOld == restNew && old[a...].elementsEqual(new[b...]) }
            return old[a..<a + 4].elementsEqual(new[b..<b + 4])
        }
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] { i += 1; j += 1; continue }
            var step: (Int, Int)?
            search: for distance in 1...(2 * window) {
                for a in max(0, distance - window)...min(distance, window) {
                    let b = distance - a
                    guard i + a <= old.count, j + b <= new.count else { continue }
                    if resumes(i + a, j + b) { step = (a, b); break search }
                }
            }
            guard let (a, b) = step else { return nil }
            hunks.append((i..<(i + a), j..<(j + b)))
            changed += max(a, b); i += a; j += b
            guard hunks.count <= maximumHunks, changed <= maximumChanged else { return nil }
        }
        return hunks
    }

    func contains(_ selection: NSRange, in value: String) -> Bool {
        let first = prefix.utf16.count, last = value.utf16.count - suffix.utf16.count
        return selection.location != NSNotFound && selection.location >= first && selection.length >= 0 &&
            selection.location <= last && selection.length <= last - selection.location
    }
}

struct SettledPassage {
    private var candidate: String
    private var changedAt: TimeInterval
    private var delivered: String
    private var wasComposing = false
    init(original: String, now: TimeInterval) {
        candidate = original; delivered = original; changedAt = now
    }
    mutating func sample(_ value: String, at time: TimeInterval, composing: Bool = false, eligible: Bool = true) -> String? {
        let finishedComposition = wasComposing && !composing
        wasComposing = composing
        if composing || finishedComposition || value != candidate { candidate = value; changedAt = time; return nil }
        guard eligible, time - changedAt >= 1.8, value != delivered else { return nil }
        delivered = value
        return value
    }

    mutating func finish(at time: TimeInterval, eligible: Bool, minimumAge: TimeInterval = 0.35) -> String? {
        guard eligible, time - changedAt >= minimumAge, candidate != delivered else { return nil }
        delivered = candidate
        return candidate
    }
}

/// Pure state machine shared by the real AX observer and deterministic tests.
/// Activity is evidence of an edit, not an assertion of authorship.
struct PassageTrackingState {
    let anchor: PassageAnchor
    private var settled: SettledPassage
    private var lastPassage: String
    private var lastChange: TimeInterval = -.infinity
    private var lastInput: TimeInterval = -.infinity
    private var eligible = false
    private var collapsed = false
    private(set) var invalidSince: TimeInterval?
    private(set) var samples = 0
    private(set) var inputEvents = 0
    private(set) var changes = 0

    init(anchor: PassageAnchor, now: TimeInterval) {
        self.anchor = anchor; lastPassage = anchor.original
        settled = SettledPassage(original: anchor.original, now: now)
    }

    mutating func input(at time: TimeInterval) {
        lastInput = time; inputEvents += 1
        // AX and global event callbacks are asynchronous and can arrive reversed.
        if time >= lastChange && time - lastChange < 0.25 { eligible = true }
    }

    mutating func sample(text: String, selection: NSRange, at time: TimeInterval) -> String? {
        samples += 1
        let passage = anchor.passage(in: text)
        guard let passage, anchor.contains(selection, in: text) else {
            // Moving within the same field is also a departure. Flush only a
            // previously observed, settled edit still present verbatim; a
            // changed anchor, unseen edit or unfinished IME must not qualify.
            let validSelection = selection.location != NSNotFound && selection.location >= 0 &&
                selection.length >= 0 && selection.location <= text.utf16.count &&
                selection.length <= text.utf16.count - selection.location
            // A chat box empties when the message is sent (Claude, ChatGPT…). The
            // last wording seen in the passage is final even if it had no time
            // to settle; only a field that became empty qualifies, never one
            // whose surrounding text changed.
            let cleared = passage == nil && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let revision = validSelection && selection.length == 0 && passage == lastPassage ? finish(at: time) :
                cleared ? finish(at: time, minimumAge: 0) : nil
            if invalidSince == nil { invalidSince = time }
            collapsed = false; eligible = false
            lastInput = -.infinity; lastChange = -.infinity
            _ = settled.sample(passage ?? anchor.original, at: time, composing: true)
            return revision
        }
        // Some hosts expose a collapsed caret during Zhuyin composition.
        // Never learn visible phonetic symbols as if they were a chosen word.
        let phoneticInput = passage.unicodeScalars.contains {
            (0x3100...0x312F).contains($0.value) || (0x31A0...0x31BF).contains($0.value)
        }
        let returning = invalidSince != nil
        invalidSince = nil; collapsed = selection.length == 0 && !phoneticInput
        if passage != lastPassage {
            eligible = !returning && time - lastInput < 1.2
            lastPassage = passage; lastChange = time; changes += 1
        }
        if returning {
            // Like re-focusing the field, re-entering the passage establishes
            // a baseline. Its click must not qualify unseen background edits.
            eligible = false; lastInput = -.infinity; lastChange = -.infinity
        }
        return settled.sample(passage, at: time, composing: !collapsed, eligible: eligible)
    }

    mutating func finish(at time: TimeInterval, minimumAge: TimeInterval = 0.35) -> String? {
        settled.finish(at: time, eligible: eligible && collapsed && invalidSince == nil, minimumAge: minimumAge)
    }

    mutating func suspend() {
        // Activity in another field must not qualify changes that happened
        // while this passage was out of focus.
        lastInput = -.infinity; lastChange = -.infinity; eligible = false
    }

    mutating func resume(text: String, selection: NSRange, at time: TimeInterval) {
        suspend()
        _ = sample(text: text, selection: selection, at: time)
        // Also clear the baseline sample's change timestamp, so the first
        // focus click cannot retrospectively qualify an unseen change.
        suspend()
    }

    var counts: [String: Int] { ["samples": samples, "input_events": inputEvents, "changes": changes] }
}

@MainActor
protocol PassageObserving: AnyObject {
    var onStop: (() -> Void)? { get set }
    var onEvent: ((String, [String: Int]) -> Void)? { get set }
    var isActive: Bool { get }
    func start(target: PasteTarget, inserted: String, receive: @escaping (String) -> Void)
    func stop(reason: String, finish: Bool)
}

@MainActor
final class PassageEditObserver: PassageObserving {
    private let readSnapshot: @MainActor (PasteTarget) -> (text: String, selection: NSRange)?
    init(snapshot: @escaping @MainActor (PasteTarget) -> (text: String, selection: NSRange)? = {
        NativePaste.focusedSnapshot(for: $0)
    }) { readSnapshot = snapshot }
    private var task: Task<Void, Never>?
    private var keyboardMonitor: Any?
    private var appChangeObserver: NSObjectProtocol?
    private var axObserver: AXObserver?
    private var target: PasteTarget?
    private var state: PassageTrackingState?
    private var receive: ((String) -> Void)?
    private var lastSample: TimeInterval = -.infinity
    private var suspended = false
    private var generation = 0
    var onStop: (() -> Void)?
    var onEvent: ((String, [String: Int]) -> Void)?
    var isActive: Bool { state != nil }

    func stop(reason: String = "cancelled", finish: Bool = false) {
        generation += 1
        let revision = finish ? state?.finish(at: ProcessInfo.processInfo.systemUptime) : nil
        let callback = receive
        if let state { onEvent?(reason, state.counts) }
        state = nil; receive = nil; suspended = false
        task?.cancel(); task = nil
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        if let appChangeObserver { NSWorkspace.shared.notificationCenter.removeObserver(appChangeObserver) }
        if let axObserver {
            if let target {
                for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification] {
                    AXObserverRemoveNotification(axObserver, target.field, name as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(axObserver), .commonModes)
        }
        axObserver = nil; target = nil; appChangeObserver = nil; keyboardMonitor = nil
        onStop?()
        if let revision { callback?(revision) }
    }

    private func sample() {
        guard let target, state != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard suspended || now - lastSample >= 0.04 else { return }
        lastSample = now
        guard NativePaste.trusted else { stop(reason: "access_changed"); return }
        guard let snapshot = readSnapshot(target) else {
            suspend(reason: "focus_paused"); return
        }
        if suspended {
            suspended = false
            // Establish a baseline before accepting any fresh activity. Host
            // autocorrection/background edits must not look like user input.
            state?.resume(text: snapshot.text, selection: snapshot.selection, at: now)
            onEvent?("resumed", state?.counts ?? [:])
            return
        }
        if let revision = state?.sample(text: snapshot.text, selection: snapshot.selection, at: now) {
            onEvent?("settled_edit", state?.counts ?? [:]); receive?(revision)
        }
        if let since = state?.invalidSince, now - since > 8 { stop(reason: "outside_passage") }
    }

    private func suspend(reason: String) {
        guard state != nil, !suspended else { return }
        if let revision = state?.finish(at: ProcessInfo.processInfo.systemUptime) { receive?(revision) }
        state?.suspend(); suspended = true
        onEvent?(reason, state?.counts ?? [:])
    }

    func start(target requested: PasteTarget, inserted requestedText: String, receive: @escaping (String) -> Void) {
        stop()
        var target = requested, inserted = requestedText
        guard PassageAnchor(expectation: target.expectation, inserted: inserted) != nil else {
            onEvent?("unsupported_passage", [:]); return
        }
        // The exact paste may have been acknowledged before a fast send.
        // Do not treat the next empty composer/new draft as edits to that paste.
        guard let baseline = readSnapshot(target) else {
            onEvent?("passage_changed_before_observation", [:]); return
        }
        if baseline.text != target.expectation.inserting(inserted) {
            // 欄位把換行寫成另一種樣子：改用欄位實際的文字當這一段的基準。
            let prefixLength = target.expectation.selection.location
            guard let range = PasteReadback.locate(inserted, in: baseline.text, from: prefixLength),
                  range.location == prefixLength else {
                onEvent?("passage_changed_before_observation", [:]); return
            }
            let host = baseline.text as NSString
            let hostPassage = host.substring(with: range)
            let before = host.replacingCharacters(in: range, with: "")
            let expectation = PasteExpectation(before: before, selection: NSRange(location: prefixLength, length: 0))
            guard PassageAnchor(expectation: expectation, inserted: hostPassage) != nil else {
                onEvent?("unsupported_passage", [:]); return
            }
            target = target.reanchored(expectation); inserted = hostPassage
            onEvent?("reanchored_to_host_text", ["host_chars": hostPassage.utf16.count])
        }
        guard let anchor = PassageAnchor(expectation: target.expectation, inserted: inserted) else {
            onEvent?("unsupported_passage", [:]); return
        }
        self.target = target; self.receive = receive
        state = PassageTrackingState(anchor: anchor, now: ProcessInfo.processInfo.systemUptime)
        lastSample = -.infinity
        let session = generation
        // Only event timing; no key codes, characters, clipboard, or other fields.
        keyboardMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.generation == session, NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return }
                // Resume and baseline first if this is the first event after
                // switching back. Do not treat an unseen background edit as
                // a correction merely because the user clicked the field.
                if self.suspended { self.sample() }
                guard !self.suspended else { return }
                self.state?.input(at: ProcessInfo.processInfo.systemUptime)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard let self, self.generation == session else { return }
                    self.sample()
                }
            }
        }
        guard keyboardMonitor != nil else { stop(reason: "input_monitor_unavailable"); return }
        var observer: AXObserver?
        if AXObserverCreate(target.pid, { _, _, _, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                Unmanaged<PassageEditObserver>.fromOpaque(context).takeUnretainedValue().sample()
            }
        }, &observer) == .success, let observer {
            axObserver = observer
            let pointer = Unmanaged.passUnretained(self).toOpaque()
            for name in [kAXValueChangedNotification, kAXSelectedTextChangedNotification] {
                AXObserverAddNotification(observer, target.field, name as CFString, pointer)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        let targetPID = target.pid
        appChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                    if app.processIdentifier == targetPID { self?.sample() }
                    else { self?.suspend(reason: "app_paused") }
                }
            }
        onEvent?("started", [:])
        task = Task { [weak self] in
            let started = ProcessInfo.processInfo.systemUptime
            while !Task.isCancelled && ProcessInfo.processInfo.systemUptime - started < 180 {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                self?.sample()
                guard self?.isActive == true else { return }
            }
            if !Task.isCancelled { self?.stop(reason: "expired", finish: true) }
        }
    }
}
