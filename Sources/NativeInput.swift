import AppKit
import AVFoundation
import Carbon
import CoreAudio

@MainActor
final class InputDeviceMonitor {
    private var listener: AudioObjectPropertyListenerBlock?
    private var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    func start(_ changed: @escaping @MainActor () -> Void) {
        guard listener == nil else { return }
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            Task { @MainActor in changed() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr {
            listener = block
        }
    }

    func stop() {
        if let listener { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener) }
        listener = nil
    }
}

@MainActor
protocol AudioRecording: AnyObject {
    var onFinished: ((Bool) -> Void)? { get set }
    var level: Float { get }
    var elapsed: Double { get }
    func start(at url: URL) async throws
    func stop()
}

@MainActor
final class Recorder: NSObject, AVAudioRecorderDelegate, AudioRecording {
    private var recorder: AVAudioRecorder?
    var onFinished: ((Bool) -> Void)?
    static let maximumDuration: TimeInterval = 599
    static var inputDeviceName: String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return "系統麥克風" }
        address.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr else { return "系統麥克風" }
        return name?.takeRetainedValue() as String? ?? "系統麥克風"
    }
    var level: Float { recorder?.updateMeters(); return recorder?.averagePower(forChannel: 0) ?? -60 }
    var elapsed: Double {
        guard let recorder else { return 0 }
        if recorder.isRecording { return recorder.currentTime }
        guard let file = try? AVAudioFile(forReading: recorder.url) else { return recorder.currentTime }
        return Double(file.length) / file.processingFormat.sampleRate
    }

    func start(at url: URL) async throws {
        let allowed: Bool
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            allowed = true
        case .notDetermined:
            // TCC delays permission prompts for background apps. Only bring
            // OwnVoice forward when a system decision is actually required;
            // authorized everyday dictation keeps the destination focused.
            NSApp.activate(ignoringOtherApps: true)
            let permission = MicrophonePermissionRequest()
            allowed = try await permission.wait { completion in
                AVCaptureDevice.requestAccess(for: .audio, completionHandler: completion)
            }
        default:
            allowed = false
        }
        try Task.checkCancellation()
        guard allowed else { throw VoiceError.message("請在系統設定 → 隱私權與安全性 → 麥克風，允許「原聲」。文字整理仍可使用。") }
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 24000,
            AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false]
        recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder?.delegate = self
        recorder?.isMeteringEnabled = true
        guard recorder?.record(forDuration: Self.maximumDuration) == true else { throw VoiceError.message("麥克風未能開始錄音。請確認目前輸入裝置。") }
    }

    nonisolated func audioRecorderDidFinishRecording(_ finishedRecorder: AVAudioRecorder, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.recorder === finishedRecorder else { return }
            self.onFinished?(flag)
        }
    }

    func stop() { recorder?.delegate = nil; recorder?.stop(); recorder = nil }
}

enum PasteOutcome { case pasted, unconfirmed, focusChanged, permissionNeeded, secureField, unavailable }

struct PasteTarget {
    let pid: pid_t
    let field: AXUIElement
    let window: AXUIElement
    let expectation: PasteExpectation
    var readEvidence: [String: Int] = [:]
    let readSession: EditorTextReadSession
    init(pid: pid_t, field: AXUIElement, window: AXUIElement, expectation: PasteExpectation,
         readEvidence: [String: Int] = [:], readSession: EditorTextReadSession = EditorTextReadSession()) {
        self.pid = pid; self.field = field; self.window = window; self.expectation = expectation
        self.readEvidence = readEvidence; self.readSession = readSession
    }
    var appName: String { NSRunningApplication(processIdentifier: pid)?.localizedName ?? "原本的 App" }
    var bundleID: String { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "unknown" }
    /// 欄位自己的寫法跟我們送出的不同時，用欄位實際的文字重新當基準，讀回來源照舊。
    func reanchored(_ expectation: PasteExpectation) -> PasteTarget {
        PasteTarget(pid: pid, field: field, window: window, expectation: expectation,
                    readEvidence: readEvidence, readSession: readSession)
    }
}

@MainActor
enum NativePaste {
    static var trusted: Bool { AXIsProcessTrusted() }

    /// Text editors may expose document contents through the parameterized
    /// text API while AXValue is empty or stale. Read one bounded document;
    /// never approximate a receipt by substring or stripped whitespace.
    static func textValue(_ element: AXUIElement, limit: Int, source: EditorTextSource? = nil) -> String? {
        textSnapshot(element, limit: limit, source: source).text
    }

    static func textSnapshot(_ element: AXUIElement, limit: Int, source: EditorTextSource? = nil) -> EditorTextSnapshot {
        EditorTextReader(characterCount: {
            var count: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXNumberOfCharactersAttribute as CFString, &count) == .success
            else { return nil }
            return (count as? NSNumber)?.intValue
        }, stringForRange: { count in
            var range = CFRange(location: 0, length: count)
            guard let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            var result: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(element,
                kAXStringForRangeParameterizedAttribute as CFString, parameter, &result) == .success
            else { return nil }
            return result as? String
        }, value: {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success
            else { return nil }
            return value as? String
        }).snapshot(limit: limit, source: source)
    }

    static func captureTarget() -> PasteTarget? {
        guard trusted, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var fieldRef: CFTypeRef?, windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &fieldRef) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &windowRef) == .success,
              let fieldRef, let windowRef else { return nil }
        let field = unsafeBitCast(fieldRef, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(field, 0.15)
        var role: CFTypeRef?, range: CFTypeRef?, fieldRole: CFTypeRef?
        AXUIElementCopyAttributeValue(field, kAXSubroleAttribute as CFString, &role)
        guard role as? String != kAXSecureTextFieldSubrole else { return nil }
        AXUIElementCopyAttributeValue(field, kAXRoleAttribute as CFString, &fieldRole)
        guard let name = fieldRole as? String, [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(name) else { return nil }
        AXUIElementCopyAttributeValue(field, kAXSelectedTextRangeAttribute as CFString, &range)
        let snapshot = textSnapshot(field, limit: 128_000)
        guard let text = snapshot.text, let selection = selectedRange(range) else { return nil }
        let expectation = PasteExpectation(before: text, selection: selection)
        guard expectation.isValid else { return nil }
        return PasteTarget(pid: front.processIdentifier, field: field,
            window: unsafeBitCast(windowRef, to: AXUIElement.self), expectation: expectation,
            readEvidence: snapshot.counts)
    }

    private static func selectedRange(_ value: CFTypeRef?) -> NSRange? {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let ax = unsafeBitCast(value, to: AXValue.self)
        guard AXValueGetType(ax) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(ax, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    static func focusedSnapshot(for target: PasteTarget) -> (text: String, selection: NSRange)? {
        guard trusted, let textSource = target.readSession.source,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid else { return nil }
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        AXUIElementSetMessagingTimeout(target.field, 0.15)
        var field: CFTypeRef?, window: CFTypeRef?, role: CFTypeRef?, range: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &field) == .success,
              AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let field, let window, CFEqual(field, target.field), CFEqual(window, target.window) else { return nil }
        AXUIElementCopyAttributeValue(target.field, kAXSubroleAttribute as CFString, &role)
        guard role as? String != kAXSecureTextFieldSubrole,
              let text = textValue(target.field, limit: 152_000, source: textSource),
              AXUIElementCopyAttributeValue(target.field, kAXSelectedTextRangeAttribute as CFString, &range) == .success,
              let selection = selectedRange(range) else { return nil }
        return (text, selection)
    }

    static func paste(_ text: String, target: PasteTarget?,
                      diagnose: ((String, [String: Int]) -> Void)? = nil) async -> PasteOutcome {
        guard trusted else { return .permissionNeeded }
        guard let target else { return .unavailable }
        // A confirmed target belongs to its existing observation session. A new
        // paste must capture a fresh target, not mutate that session's source.
        guard target.readSession.source == nil else { return .unavailable }
        guard let expected = target.expectation.inserting(text), expected != target.expectation.before else { return .unavailable }
        var receipt = ExactPasteReceipt(expected: expected, before: target.expectation.before, inserted: text)
        var observed: String?
        var observedEvidence: [String: Int] = [:]
        var sampling = false
        func sample(_ source: Int) {
            guard !sampling, receipt.canSample(at: ProcessInfo.processInfo.systemUptime), trusted else { return }
            sampling = true
            defer { sampling = false }
            var subrole: CFTypeRef?
            AXUIElementCopyAttributeValue(target.field, kAXSubroleAttribute as CFString, &subrole)
            guard subrole as? String != kAXSecureTextFieldSubrole else { return }
            var direct: CFTypeRef?
            AXUIElementCopyAttributeValue(target.field, kAXValueAttribute as CFString, &direct)
            let textSource: EditorTextSource?
            if direct as? String == expected {
                observed = expected
                textSource = .value
            } else {
                let snapshot = textSnapshot(target.field, limit: 152_000)
                observed = snapshot.text; observedEvidence = snapshot.counts
                // This value was already read for the fast path. Keep only
                // representation counts when it disagrees, without more AX I/O.
                let directText = direct as? String
                observedEvidence["direct_value_chars"] = directText?.utf16.count ?? -1
                observedEvidence["direct_value_ends_lf"] = directText?.hasSuffix("\n") == true ? 1 : 0
                textSource = snapshot.source
            }
            receipt.observe(observed, at: ProcessInfo.processInfo.systemUptime, source: source)
            if receipt.acknowledged, let textSource {
                target.readSession.confirm(textSource)
            }
        }
        let changes = PasteValueObserver()
        AXUIElementSetMessagingTimeout(target.field, 0.15)
        // Register before preflight, so registration cannot widen the gap
        // between the final field/selection checks and key dispatch.
        let notifications = changes.start(pid: target.pid, field: target.field) { sample(2) }
        defer { receipt.stop(); changes.stop() }
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == target.pid else { return .focusChanged }
        let app = AXUIElementCreateApplication(target.pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        AXUIElementSetMessagingTimeout(target.field, 0.15)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value else { return .unavailable }
        let element = unsafeBitCast(value, to: AXUIElement.self)
        var window: CFTypeRef?, range: CFTypeRef?
        AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window)
        AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &range)
        guard CFEqual(element, target.field), let window, CFEqual(window, target.window) else { return .focusChanged }
        let beforeSnapshot = textSnapshot(element, limit: 128_000)
        guard beforeSnapshot.text == target.expectation.before,
              selectedRange(range) == target.expectation.selection else { return .focusChanged }
        var subrole: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole)
        if subrole as? String == kAXSecureTextFieldSubrole { return .secureField }
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return .unavailable }
        var representation: [String: Int] = ["selection_location": target.expectation.selection.location,
            "selection_length": target.expectation.selection.length, "inserted_chars": text.utf16.count,
            "inserted_ends_lf": text.hasSuffix("\n") ? 1 : 0, "value_notifications": notifications ? 1 : 0]
        for (key, value) in target.readEvidence { representation["capture_" + key] = value }
        for (key, value) in beforeSnapshot.counts { representation["before_" + key] = value }
        // Persist evidence only with the outcome, not between the final focus
        // check and dispatch. Diagnostics must not lengthen that race window.
        let clipboard = ClipboardLease(text: text)
        down.flags = .maskCommand; up.flags = .maskCommand
        let started = ProcessInfo.processInfo.systemUptime
        receipt.arm(at: started)
        // Keep dispatch bound to the captured app if activation changes while
        // the system is delivering the event. Field/window checks still apply.
        down.postToPid(target.pid); up.postToPid(target.pid)
        let deadline = started + 1.5
        while true {
            guard !Task.isCancelled else { return .unconfirmed }
            // Probe immediately; a notification can latch an exact value in
            // between polls, before a quick send clears or replaces the field.
            sample(1)
            if receipt.acknowledged {
                clipboard.restoreAfterAcknowledgement()
                var evidence = representation
                evidence["expected_chars"] = expected.utf16.count
                evidence["ack_source"] = receipt.source
                evidence["ack_match"] = receipt.match.rawValue
                evidence["ack_text_source"] = target.readSession.source?.rawValue ?? 0
                evidence["ack_elapsed_ms"] = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
                diagnose?("exact_match", evidence)
                return .pasted
            }
            if ProcessInfo.processInfo.systemUptime >= deadline { break }
            if !clipboard.stillOwned {
                diagnose?("clipboard_changed", representation)
                return .unconfirmed
            }
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return .unconfirmed }
        }
        var evidence = representation
        for (key, value) in PasteReadbackSummary.counts(expected: expected, observed: observed,
            insertion: NSRange(location: target.expectation.selection.location, length: text.utf16.count)) {
            evidence[key] = value
        }
        for (key, value) in observedEvidence { evidence["observed_" + key] = value }
        diagnose?(observed == nil ? "unreadable" :
                    observed == target.expectation.before ? "unchanged" : "different_value",
                  evidence)
        // A slow target must never receive the previous clipboard contents.
        // Keep the prepared text available; don't claim that delivery succeeded.
        return .unconfirmed
    }
}
