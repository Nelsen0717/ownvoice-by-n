import AppKit
import AVFoundation
import Carbon
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

struct Entry: Codable, Identifiable {
    var id = UUID()
    var date = Date()
    var raw: String
    var polished: String
    var audio: String?
    var source: String
    var inputDevice: String? = nil
    var isFailedRecording: Bool { source == "recording_failed" || source == "voice_seed_failed" }
}

struct LearnedEdit: Identifiable {
    var id: Int
    var before: String
    var after: String
}

enum WorkStage: Equatable { case idle, recording, working }

/// 一次口述要做什麼：照說的輸入、翻成另一種語言、或當成指令與問題。
enum InputMode: String, CaseIterable {
    case dictation, translate, ask, rewrite
    var title: String {
        switch self { case .dictation: return "口述"; case .translate: return "翻譯"; case .ask: return "問答"; case .rewrite: return "整理" }
    }
}

/// 翻譯模式可選的目標語言。
let translateTargets: [(String, String)] = [("en", "英文"), ("zh-TW", "繁體中文"), ("ja", "日文"), ("ko", "韓文"), ("es", "西班牙文"), ("fr", "法文"), ("de", "德文")]

@MainActor
final class VoiceStore: ObservableObject {
    static let shared = VoiceStore()
    @Published var section = "輸入" {
        didSet { if section == "會議" && oldValue != "會議" { meetingLibrary.startPolling() } }
    }
    private var meetingWindowObserver: NSObjectProtocol?
    @Published var stage: WorkStage = .idle {
        // 口述結果回來（回到閒著）的那一刻：會議中辨識要再隔 1 秒才恢復送
        didSet {
            // 這一刻不重開引擎（總開關剛打開也一樣）：使用者可能馬上再口述，重開會讓他多等一次模型載入
            if stage == .idle && oldValue != .idle {
                dictationIdleSince = ProcessInfo.processInfo.systemUptime
            }
        }
    }
    /// 口述最後一次閒下來的時間（systemUptime）；fn 按著也算忙。
    private var dictationIdleSince: TimeInterval = 0
    private var dictationKeyHeld = false
    private var dictationKeyHeldSince: TimeInterval = 0
    /// 會議中辨識的總開關（MeetingLive.swift 的 MeetingLiveSwitch）。預設關。
    @Published var meetingLiveEnabled = false
    let meetingLiveSmallMemory = MeetingLiveSwitch.smallMemory()
    @Published var status = "準備好了，照平常的方式說。"
    @Published var raw = ""
    @Published var output = ""
    @Published var generated = ""
    @Published var mode = "dictation"
    @Published var entries: [Entry] = []
    @Published var error: String?
    @Published var level: Float = 0
    @Published var elapsed: Double = 0
    @Published var engineStatus: [String: Any] = [:]
    @Published var learnedCount = 0
    @Published var learnedEdits: [LearnedEdit] = []
    @Published var automaticLearning = true
    @Published var automaticEdits: [AutomaticEdit] = []
    @Published var automaticTerms: [AutomaticTerm] = []
    @Published var automaticLearningAvailable = false
    @Published var watchingEdits = false
    @Published var deliveryApp = ""
    @Published private(set) var pastePreview: PastePreview?
    @Published var feedback: VoiceFeedback = .none
    @Published var lastAppliedTerms: [String] = []
    /// 這次口述自動套用、從他過去改字學來的詞（不含字庫格式與手動範例）。
    @Published var lastAppliedLearned: [AppliedLearnedTerm] = []
    @Published var learningNote = "短詞修改會自動累積，整段語氣由你決定要不要記住。"
    @Published var referenceAudio = ""
    @Published var referenceText = ""
    @Published var narration = ""
    @Published var narrationFile = ""
    @Published var keepAudio = true
    @Published var autoCurate = true
    @Published var voiceClips: [VoiceClip] = []
    @Published var voiceBankSeconds: Double = 0
    @Published var voiceBankAvailable: Bool? = nil
    @Published var voiceBankNote = "平常口述時，自動初篩可用的聲音片段。"
    @Published var recordingForSeed = false
    @Published var seedTranscript = ""
    @Published var autoPaste = true
    @Published var usePronunciationPreferences = true
    @Published var pronunciationObservations: [PronunciationObservation] = []
    @Published var pronunciationCatalogCount = 0
    @Published var pronunciationLearningWarning: String?
    @Published var storage = VoiceStorageSnapshot()
    @Published var audioBudgetGiB = 2
    @Published var inputDeviceName = Recorder.inputDeviceName
    @Published var shortcutReady = false
    @Published private(set) var dictationShortcut = DictationShortcut.standard
    @Published var shortcutError: String?
    @Published var hasUnsavedHistory = false
    @Published private(set) var preparedPaste: PreparedPaste?
    @Published var pasteHint = "先點要輸入的位置，確認下方按鈕上的 App 名稱，再貼上。"
    @Published var playSounds = true
    @Published var muteOthersWhileRecording = true
    /// 邊說邊辨識：錄音中就在停頓處切段先辨識、先整理，停下來幾乎不用等。預設關閉。
    @Published var streamWhileSpeaking = false
    @Published var launchAtLogin = false
    @Published var showInDock = true
    @Published var translateTarget = "en"
    @Published var askProvider = "local"
    @Published private(set) var activeMode: InputMode = .dictation
    @Published var typelessRunning = false
    /// Typeless 留在這台 Mac 的紀錄與設定；nil 表示沒找到或都搬完了。
    @Published var typelessSummary: TypelessImport.Summary?
    @Published var vocabularyNote = ""
    let root: URL
    let data: URL
    let engine: EngineClient
    private let diagnostics: FlowDiagnostics
    private let defaults: UserDefaults
    let recorder: AudioRecording
    private let captureInputTarget: () -> PasteTarget?
    private let inputPermissionAvailable: () -> Bool
    private let pasteText: (String, PasteTarget?) async -> PasteOutcome
    private let presentsWindows: Bool
    private let inputMonitor = InputDeviceMonitor()
    let shortcut: GlobalShortcut
    let pasteShortcut = GlobalShortcut()
    let translateShortcut = GlobalShortcut()
    let askShortcut = GlobalShortcut()
    let sounds = VoiceSounds()
    /// 會議錄音（連按兩下右 ⌘）：自己的錄音與整理行程，不經過口述的錄音器與引擎。
    let meeting: MeetingController
    /// 側欄「會議」的資料：清單、記錄頁、人物頁（改動都經過 engine/meeting_names.py）。
    let meetingLibrary: MeetingLibrary
    private let outputMute = OutputMute()
    private var muteTask: Task<Void, Never>?
    private var fnGesture = FunctionKeyGesture()
    /// 會議錄音的連按兩下右 ⌘。跟 fn 的手勢完全分開，不看也不改口述的狀態。
    private var commandTaps = RightCommandDoubleTap()
    private var fnDelayTask: Task<Void, Never>?
    private var stopWhenRecordingStarts = false
    private var meter: Timer?
    private var recordedFile: URL?
    private var preservePendingOnCancel = false
    private var retainPendingAudio = false
    private var pasteTarget: PasteTarget?
    private var pasteAfterRecording = false
    private var task: Task<Void, Never>?
    private var dictationPreparation: Task<Void, Never>?
    /// 這次錄音有沒有送出過邊說邊辨識（送過才在停下來時改叫 stream_finish）、中途有沒有失敗。
    private var streamStepSent = false
    private var streamFailed = false
    private var player: AVAudioPlayer?
    private var hud: NSPanel?
    private var pastePalette: PastePalette?
    private var generation = 0
    private var recordingEntryID = UUID()
    private var recordingDeviceName = "來源未記錄"
    private var historyRecovery: (file: URL, keepAudio: Bool)?
    private let editObserver: PassageObserving
    private var editorLearningTask: Task<Void, Never>?
    private var editorSession = UUID().uuidString
    private var editorOrigin = UUID().uuidString
    private var editorBaseline = ""
    private var editorRevision = 0
    private var outputHistoryTask: Task<Void, Never>?
    private var outputHistoryDirty = false
    private var learningWrites: Task<Void, Never>?
    private var hudDismissTask: Task<Void, Never>?
    private var hudVisibilityRevision = 0
    private var destinationTask: Task<Void, Never>?
    private var lastLearnedEdit: AutomaticEdit?

    var seedScript: VoiceSeedScript? {
        guard let bytes = try? Data(contentsOf: root.appendingPathComponent("config/voice-seed.json")) else { return nil }
        return try? JSONDecoder().decode(VoiceSeedScript.self, from: bytes)
    }

    var busy: Bool { stage != .idle }
    var sampleEntries: [Entry] { entries.filter { $0.audio != nil && !$0.raw.isEmpty } }

    init(root overrideRoot: URL? = nil, data overrideData: URL? = nil,
         defaults: UserDefaults = .standard, activateServices: Bool = true,
         recorder: AudioRecording? = nil,
         captureInputTarget: (() -> PasteTarget?)? = nil,
         inputPermissionAvailable: (() -> Bool)? = nil,
         pasteText: ((String, PasteTarget?) async -> PasteOutcome)? = nil,
         editObserver: PassageObserving? = nil, shortcut: GlobalShortcut? = nil) {
        let bundled = Bundle.main.url(forResource: "project-path", withExtension: "txt")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) }
        root = overrideRoot ?? URL(fileURLWithPath: bundled ?? FileManager.default.currentDirectoryPath)
        data = overrideData ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OwnVoice")
        self.shortcut = shortcut ?? GlobalShortcut()
        self.defaults = defaults
        dictationShortcut = DictationShortcut.load(from: defaults)
        self.recorder = recorder ?? Recorder()
        self.captureInputTarget = captureInputTarget ?? NativePaste.captureTarget
        self.inputPermissionAvailable = inputPermissionAvailable ?? { NativePaste.trusted }
        self.editObserver = editObserver ?? PassageEditObserver()
        presentsWindows = activateServices
        engine = EngineClient(root: root, data: data)
        meeting = MeetingController(root: root, data: data, presentsWindows: activateServices)
        meetingLibrary = MeetingLibrary(meetingsDirectory: data.appendingPathComponent("meetings"),
                                        commands: EngineMeetingCommands(root: root, data: data))
        SpeakerPalette.removeLegacyStorage(defaults)   // 舊版存過的「名字 → 顏色」（現在顏色用算的，不留人名）
        diagnostics = FlowDiagnostics(data: data)
        let flowDiagnostics = diagnostics
        self.pasteText = pasteText ?? { text, target in
            await NativePaste.paste(text, target: target) { reason, counts in
                flowDiagnostics.record("paste_readback", app: target?.bundleID ?? "", reason: reason, counts: counts)
            }
        }
        try? FileManager.default.createDirectory(at: data.appendingPathComponent("recordings"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.createDirectory(at: data.appendingPathComponent("exports"), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let bytes = try? Data(contentsOf: data.appendingPathComponent("history.json")),
           let saved = try? JSONDecoder().decode([Entry].self, from: bytes) { entries = saved }
        referenceAudio = defaults.string(forKey: "referenceAudio") ?? ""
        referenceText = defaults.string(forKey: "referenceText") ?? ""
        keepAudio = defaults.object(forKey: "keepAudio") as? Bool ?? true
        autoCurate = defaults.object(forKey: "autoCurate") as? Bool ?? true
        autoPaste = defaults.object(forKey: "autoPaste") as? Bool ?? true
        automaticLearning = defaults.object(forKey: "automaticLearning") as? Bool ?? true
        usePronunciationPreferences = defaults.object(forKey: "usePronunciationPreferences") as? Bool ?? true
        let savedBudget = defaults.integer(forKey: "audioBudgetGiB")
        audioBudgetGiB = [1, 2, 5, 10].contains(savedBudget) ? savedBudget : 2
        playSounds = defaults.object(forKey: "playSounds") as? Bool ?? true
        muteOthersWhileRecording = defaults.object(forKey: "muteOthersWhileRecording") as? Bool ?? true
        streamWhileSpeaking = defaults.object(forKey: "streamWhileSpeaking") as? Bool ?? false
        meetingLiveEnabled = MeetingLiveSwitch.isOn(defaults)
        showInDock = defaults.object(forKey: "showInDock") as? Bool ?? true
        translateTarget = translateTargets.contains(where: { $0.0 == defaults.string(forKey: "translateTarget") }) ? defaults.string(forKey: "translateTarget")! : "en"
        askProvider = ["local", "claude"].contains(defaults.string(forKey: "askProvider") ?? "") ? defaults.string(forKey: "askProvider")! : "local"
        sounds.enabled = playSounds
        refreshStorage()
        engine.progress = { [weak self] text in self?.status = text }
        self.recorder.onFinished = { [weak self] success in self?.finishRecording(successfully: success) }
        self.shortcut.action = { [weak self] in self?.toggleRecording(fromShortcut: true) }
        self.shortcut.functionPress = { [weak self] in self?.functionKeyPressed() }
        self.shortcut.functionRelease = { [weak self] in self?.functionKeyReleased() }
        self.shortcut.functionInterrupt = { [weak self] in self?.functionKeyInterrupted() }
        self.shortcut.functionShift = { [weak self] in self?.functionKeyMode(.startTranslate) }
        self.shortcut.functionSpace = { [weak self] in self?.functionKeyMode(.startAsk) }
        self.shortcut.functionOption = { [weak self] in self?.functionKeyMode(.startRewrite) }
        self.shortcut.functionRightCommand = { [weak self] down, time, others in self?.rightCommandChanged(down, at: time, othersHeld: others) }
        self.shortcut.functionOtherKey = { [weak self] in self?.commandTaps.otherKey() }
        connectMeeting()
        pasteShortcut.action = { [weak self] in self?.pasteLatest() }
        translateShortcut.action = { [weak self] in self?.toggleRecording(fromShortcut: true, mode: .translate) }
        askShortcut.action = { [weak self] in self?.toggleRecording(fromShortcut: true, mode: .ask) }
        self.editObserver.onStop = { [weak self] in self?.watchingEdits = false }
        if activateServices {
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            diagnostics.record("native_ready", reason: "\(version) (\(build))", counts: ["pid": Int(ProcessInfo.processInfo.processIdentifier),
                "microphone_permission": AVCaptureDevice.authorizationStatus(for: .audio).rawValue,
                "paste_permission": self.inputPermissionAvailable() ? 1 : 0])
            inputMonitor.start { [weak self] in
                guard let self else { return }
                // Never combine two recording routes into a supposedly complete take.
                if self.stage == .recording { self.finishRecording(successfully: false) }
                self.inputDeviceName = Recorder.inputDeviceName
            }
            self.shortcut.register(dictationShortcut); shortcutReady = self.shortcut.registered
            if !shortcutReady && dictationShortcut.functionKey {
                // fn 攔截需要輔助使用權限；先退回組合鍵，口述不中斷。
                self.shortcut.register(.combo); shortcutReady = self.shortcut.registered
            }
            registerModeShortcuts()
            pasteShortcut.register(DictationShortcut(keyCode: 9, modifiers: UInt32(controlKey | cmdKey)))
            diagnostics.record("shortcut_ready", reason: shortcutReady ? (self.shortcut.configuration?.functionKey == true ? "fn" : "registered") : "unavailable")
            launchAtLogin = SMAppService.mainApp.status == .enabled
            applyDockPreference()
            refreshTypelessPresence()
            refreshTypelessArchive()
            meeting.activate()
            Task { await refreshStatus() }
        }
    }

    /// 翻譯與問答的組合鍵跟著主快捷鍵走：多按 ⇧ 是翻譯、多按 ⌘ 是問答。fn 模式改由 fn 鍵本身處理。
    private func registerModeShortcuts() {
        guard presentsWindows else { return }
        let active = shortcut.configuration ?? dictationShortcut
        if active.functionKey {
            translateShortcut.stop(); askShortcut.stop()
        } else {
            translateShortcut.register(active.withShift)
            askShortcut.register(active.withCommand)
        }
    }

    /// 目前生效的主快捷鍵（fn 註冊失敗時會退回組合鍵）。
    var effectiveShortcut: DictationShortcut { shortcut.configuration ?? dictationShortcut }

    func refreshTypelessPresence() {
        typelessRunning = NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == "now.typeless.desktop" }
    }

    // MARK: 從 Typeless 搬家

    func refreshTypelessArchive() {
        guard TypelessArchive.available else { typelessSummary = nil; return }
        let records = (try? TypelessArchive.records()) ?? []
        let settings = TypelessArchive.settings()
        let summary = TypelessImport.summary(records: records, entries: entries, settings: settings, settingsToApply: typelessSettingsToApply(settings))
        typelessSummary = (summary.found == 0 && summary.imported == 0 && summary.settingsToApply == 0) ? nil : summary
    }

    /// 只比對能一對一對應的開關；翻譯目標與快捷鍵不自動套用（Typeless 的翻譯目標多半只是它的預設值）。
    private func typelessSettingsToApply(_ settings: TypelessSettings?) -> Int {
        guard let settings else { return 0 }
        var count = 0
        if let value = settings.launchAtLogin, value != launchAtLogin { count += 1 }
        if let value = settings.sounds, value != playSounds { count += 1 }
        if let value = settings.showInDock, value != showInDock { count += 1 }
        if let value = settings.muteBackground, value != muteOthersWhileRecording { count += 1 }
        return count
    }

    /// 一鍵搬家：口述紀錄進最近的輸入、不同的開關跟著 Typeless 的設定。只讀它的檔案，不改。
    func importFromTypeless() {
        guard !busy, !hasUnsavedHistory else { return }
        do {
            let records = try TypelessArchive.records()
            let merged = TypelessImport.merge(records, into: entries)
            entries = merged.entries
            var applied = 0
            if let settings = TypelessArchive.settings() {
                if let value = settings.launchAtLogin, value != launchAtLogin { setLaunchAtLogin(value); applied += 1 }
                if let value = settings.sounds, value != playSounds { playSounds = value; saveSoundPreference(); applied += 1 }
                if let value = settings.showInDock, value != showInDock { showInDock = value; applyDockPreference(); applied += 1 }
                if let value = settings.muteBackground, value != muteOthersWhileRecording { muteOthersWhileRecording = value; saveMutePreference(); applied += 1 }
            }
            let saved = merged.added == 0 || persist()
            diagnostics.record("typeless_import", reason: saved ? "saved" : "unsaved", counts: ["added": merged.added, "settings": applied])
            error = nil
            if merged.added == 0 && applied == 0 { status = "Typeless 的紀錄和設定之前都搬過了。" }
            else {
                var pieces: [String] = []
                if merged.added > 0 { pieces.append("已從 Typeless 搬來 \(merged.added) 筆口述") }
                if applied > 0 { pieces.append("套用了 \(applied) 項設定") }
                status = pieces.joined(separator: "，") + (saved ? "。" : "，但紀錄還沒存檔。")
            }
            refreshTypelessArchive()
        } catch { self.error = "讀不到 Typeless 的紀錄：\(error.localizedDescription)" }
    }

    /// 收回：只移除搬進來的那些紀錄，Typeless 自己的檔案不動。
    func removeTypelessImports() {
        guard !busy, !hasUnsavedHistory else { return }
        let before = entries.count
        entries.removeAll(where: TypelessImport.isImported)
        let saved = persist()
        diagnostics.record("typeless_import_removed", reason: saved ? "saved" : "unsaved", counts: ["removed": before - entries.count])
        status = "已移除 \(before - entries.count) 筆搬來的紀錄；Typeless 自己的資料沒有動。"
        refreshTypelessArchive()
    }

    // MARK: 字庫

    /// 把貼上的名稱加進個人字庫（逗號、頓號或換行分開）；引擎立刻採用，不用重啟。
    func addVocabulary(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task {
            do {
                let result = try await engine.call("add_vocabulary", ["text": trimmed])
                adoptVocabulary(result)
                let added = result["added"] as? [String] ?? []
                vocabularyNote = added.isEmpty ? "這些名稱字庫裡已經有了。" : "已加入：" + added.joined(separator: "、")
            } catch { self.error = error.localizedDescription }
        }
    }

    func removeVocabulary(_ term: String) {
        Task {
            do {
                let result = try await engine.call("remove_vocabulary", ["term": term])
                adoptVocabulary(result)
                vocabularyNote = (result["removed"] as? Bool == true) ? "已移除「\(term)」。" : "「\(term)」不是自己加的名稱，沒有變動。"
            } catch { self.error = error.localizedDescription }
        }
    }

    /// 會議記錄上按「改，以後都記得」：把這個詞加進個人字庫。回傳是不是新加的（復原時只拿掉新加的）。
    func rememberMeetingTerm(_ term: String) async -> Bool {
        do {
            let result = try await engine.call("add_vocabulary", ["text": term])
            adoptVocabulary(result)
            return !(result["added"] as? [String] ?? []).isEmpty
        } catch { return false }
    }

    /// 打開主視窗、跳到某一場會議的記錄頁（整理好面板的「打開記錄」）。
    func openMeeting(_ folder: URL) {
        section = "會議"
        meetingLibrary.open(folder)
        showMain()
    }

    private func adoptVocabulary(_ result: [String: Any]) {
        if let terms = result["vocabulary_terms"] { engineStatus["vocabulary_terms"] = terms }
        if let personal = result["personal_terms"] { engineStatus["personal_terms"] = personal }
    }

    // MARK: fn 鍵手勢

    func functionKeyPressed() {
        dictationKeyHeld = true; dictationKeyHeldSince = ProcessInfo.processInfo.systemUptime
        _ = fnGesture.press(at: ProcessInfo.processInfo.systemUptime, recording: stage != .idle)
        fnDelayTask?.cancel()
        fnDelayTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(FunctionKeyGesture.startDelay * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.applyFunctionKey(self.fnGesture.delayElapsed())
        }
    }
    func functionKeyReleased() {
        dictationKeyHeld = false; dictationIdleSince = ProcessInfo.processInfo.systemUptime
        fnDelayTask?.cancel()
        applyFunctionKey(fnGesture.release(at: ProcessInfo.processInfo.systemUptime, recording: stage != .idle))
    }
    func functionKeyInterrupted() {
        dictationKeyHeld = false; dictationIdleSince = ProcessInfo.processInfo.systemUptime
        fnDelayTask?.cancel()
        applyFunctionKey(fnGesture.interrupt(at: ProcessInfo.processInfo.systemUptime, recording: stage != .idle))
    }
    /// 連按兩下右 ⌘：會議錄音開始或結束（判斷見 RightCommandDoubleTap）。口述錄音中、整理中也照樣切換，不動口述。
    func rightCommandChanged(_ down: Bool, at time: TimeInterval, othersHeld: Bool) {
        if down { commandTaps.press(at: time, othersHeld: othersHeld); return }
        if commandTaps.release(at: time) { meeting.toggleFromShortcut() }
    }
    /// 會議錄音只借用這幾樣：抓游標、貼文字（同一套貼入與收據）、提示音、流程診斷。
    /// 會議錄音進行中，口述不把電腦聲音靜音：要聽得到會議，也要錄得到對方。
    private func connectMeeting() {
        meeting.captureTarget = { [weak self] in self?.captureInputTarget() }
        meeting.paste = { [weak self] text, target in
            guard let self else { return .unavailable }
            return await self.pasteText(text, target)
        }
        meeting.dictationBusy = { [weak self] in self?.busy ?? false }
        // 會議中辨識：口述按鍵一按下去就不送新的 step；口述結果回來隔 1 秒才恢復
        meeting.dictationIdleFor = { [weak self] in
            guard let self else { return .infinity }
            let r = MeetingLiveSwitch.dictationIdle(busy: self.busy, keyHeld: self.dictationKeyHeld, keyHeldSince: self.dictationKeyHeldSince,
                                                    idleSince: self.dictationIdleSince, now: ProcessInfo.processInfo.systemUptime)
            if r.clearKey {
                // fn 放開的事件漏掉了：只清排程這邊的旗標，逐字不要一直停到下一次按 fn
                self.dictationKeyHeld = false
                self.diagnostics.record("meeting_live_key_stale", reason: "release_missed")
            }
            return r.idle
        }
        meeting.liveEnabled = { [weak self] in self?.meetingLiveEnabled ?? false }
        meeting.liveSmallMemory = meetingLiveSmallMemory
        meeting.engineCall = { [weak self] op, args in
            guard let self else { throw VoiceError.message("原聲已經結束") }
            return try await self.engine.call(op, args)
        }
        engine.extraEnvironment = { [weak self] in self?.meetingLiveEnabled == true ? ["OWNVOICE_MEETING_LIVE": "1"] : [:] }
        // 按鍵監聽真的在跑（fn 模式）才教他用連按兩下右 ⌘ 結束；組合鍵模式只能從選單列。
        meeting.shortcutHint = { [weak self] in
            guard let self, self.shortcut.registered, let config = self.shortcut.configuration else { return "" }
            return config.meetingLabel
        }
        meeting.playCue = { [weak self] cue in self?.sounds.play(cue) }
        meeting.openRecord = { [weak self] folder in self?.openMeeting(folder) }
        meetingLibrary.reprocess = { [weak self] folder in self?.meeting.reprocess(folder) ?? .processing }
        meetingLibrary.reprocessState = { [weak self] folder in self?.meeting.reprocessState(folder) ?? .processing }
        meetingLibrary.shortcutHint = { [weak self] in self?.meeting.shortcutHint() ?? "" }
        meetingLibrary.rememberTerm = { [weak self] term in await self?.rememberMeetingTerm(term) ?? false }
        meetingLibrary.forgetTerm = { [weak self] term in self?.removeVocabulary(term) }
        meetingLibrary.record = { [weak self] event, reason in self?.diagnostics.record(event, reason: reason) }
        // 會議頁的輪詢：主視窗看得到、而且在「會議」這一頁才跑；每一輪都再問一次（關窗、切頁就自己停）。
        meetingLibrary.shouldPoll = { [weak self] in
            guard let self, self.section == "會議" else { return false }
            return NSApp.windows.contains { !($0 is NSPanel) && $0.isVisible && !$0.isMiniaturized }
        }
        meetingWindowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            guard !(note.object is NSPanel) else { return }
            Task { @MainActor in if self?.section == "會議", self?.meetingLibrary.polling == false { self?.meetingLibrary.startPolling() } }
        }
        meeting.record = { [weak self] event, reason in self?.diagnostics.record(event, reason: reason) }
        meeting.recordingChanged = { [weak self] active in
            guard let self else { return }
            // 總開關在口述忙或開會中被打開、引擎還沒帶到：會議開始前（還沒送任何會議指令）最晚在這裡補上；會議結束也看一次
            self.applyMeetingLiveSwitch(meetingStarting: active)
            guard active else { return }
            self.muteTask?.cancel(); self.muteTask = nil; self.outputMute.release()
        }
    }
    func functionKeyMode(_ decision: FunctionKeyGesture.Decision) {
        fnDelayTask?.cancel()
        applyFunctionKey(fnGesture.modeKey(decision, at: ProcessInfo.processInfo.systemUptime))
    }
    private var microphoneStarting: Bool { stage == .working && recordedFile != nil && meter == nil && task != nil }
    private func applyFunctionKey(_ decision: FunctionKeyGesture.Decision) {
        switch decision {
        case .none: return
        case .start: if stage == .idle { toggleRecording(fromShortcut: true) }
        case .startTranslate: if stage == .idle { toggleRecording(fromShortcut: true, mode: .translate) }
        case .startAsk: if stage == .idle { toggleRecording(fromShortcut: true, mode: .ask) }
        case .startRewrite: if stage == .idle { toggleRecording(fromShortcut: true, mode: .rewrite) }
        case .switchTranslate: switchMode(.translate)
        case .switchAsk: switchMode(.ask)
        case .switchRewrite: switchMode(.rewrite)
        case .stop:
            if stage == .recording { finishRecording() }
            else if microphoneStarting { stopWhenRecordingStarts = true }
        case .cancelStart:
            if stage == .recording || microphoneStarting { cancel() }
        }
    }

    /// 錄到一半才決定要翻譯或問答：模式只影響說完後的處理，所以隨時可以改。
    private func switchMode(_ mode: InputMode) {
        guard stage == .recording || microphoneStarting, !recordingForSeed, activeMode != mode else { return }
        activeMode = mode
        diagnostics.record("mode_switched", reason: mode.rawValue)
        switch mode {
        case .translate: status = "說完會翻成" + (translateTargets.first(where: { $0.0 == translateTarget })?.1 ?? translateTarget) + "。"
        case .rewrite:
            status = "說完會整理成書面。"
            // 說到一半才改成整理：不等下一輪保溫，現在就開始載改寫模型。
            if stage == .recording {
                Task { [weak self] in _ = try? await self?.engine.call("prepare_dictation", ["rewrite": true]) }
            }
        default: status = "說完會當成問題回答。"
        }
    }

    // MARK: 系統整合

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            self.error = "登入時自動開啟目前無法更改：\(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }
    func applyDockPreference() {
        defaults.set(showInDock, forKey: "showInDock")
        guard presentsWindows else { return }
        NSApp.setActivationPolicy(showInDock ? .regular : .accessory)
    }
    func saveSoundPreference() { defaults.set(playSounds, forKey: "playSounds"); sounds.enabled = playSounds }
    func saveStreamPreference() { defaults.set(streamWhileSpeaking, forKey: "streamWhileSpeaking") }
    /// 打開時不當場重開引擎（使用者接著口述會多等一次模型載入）；引擎沒帶到開關的話，
    /// 等「會議結束後」或「下一場會議開始前（還沒送任何會議指令）」再重開（applyMeetingLiveSwitch）。關掉不用重開，App 不再送指令就好。
    func saveMeetingLivePreference() {
        defaults.set(meetingLiveEnabled, forKey: MeetingLiveSwitch.key)
        diagnostics.record("meeting_live_switch", reason: meetingLiveEnabled ? "on" : "off")
    }

    /// 總開關開著、引擎卻是在打開之前啟動的：只在會議開始前與會議結束後呼叫（recordingChanged），
    /// 條件對了（口述閒著、引擎沒有指令在路上、沒在錄會議）就重開一次。meetingStarting：會議剛按下開始、還沒送任何會議指令。
    func applyMeetingLiveSwitch(meetingStarting: Bool = false) {
        guard MeetingLiveSwitch.shouldRelaunchEngine(enabled: meetingLiveEnabled, engineRunning: engine.isRunning,
                                                     engineHasSwitch: engine.launchedEnvironment?["OWNVOICE_MEETING_LIVE"] == "1",
                                                     dictationIdle: stage == .idle, meetingRecording: meeting.isActive && !meetingStarting) else { return }
        if engine.relaunchIfIdle() { diagnostics.record("meeting_live_engine_relaunch", reason: meetingStarting ? "meeting_start" : "meeting_end") }
    }
    func saveMutePreference() { defaults.set(muteOthersWhileRecording, forKey: "muteOthersWhileRecording"); if !muteOthersWhileRecording { outputMute.release() } }
    func saveTranslateTarget() { defaults.set(translateTarget, forKey: "translateTarget") }
    func saveAskProvider() { defaults.set(askProvider, forKey: "askProvider") }

    @discardableResult func updateShortcut(_ value: DictationShortcut) -> Bool {
        guard !busy else { shortcutError = "這段口述完成後，就能更換快捷鍵。"; return false }
        if let problem = value.validationError { shortcutError = problem; return false }
        guard shortcut.register(value) else {
            shortcutError = "這組按鍵目前無法使用，可能已被其他 App 占用。原來的設定已保留。"
            shortcutReady = shortcut.registered
            return false
        }
        dictationShortcut = value; value.save(to: defaults)
        shortcutReady = true; shortcutError = nil
        registerModeShortcuts()
        return true
    }

    func showSettings() { section = "設定"; showMain() }

    func dismissFeedback() {
        guard !busy else { return }
        hudDismissTask?.cancel(); hideHUD()
    }

    func refreshStatus() async {
        refreshStorage()
        do {
            engineStatus = try await engine.call("status")
            if let revision = engineStatus["source_revision"] as? String {
                diagnostics.record("engine_ready", reason: revision,
                    counts: ["pid": engineStatus["pid"] as? Int ?? 0])
            }
            updateAutomaticLearning(engineStatus["automatic_learning"])
            updatePronunciationLearning(engineStatus["pronunciation_learning"])
            learnedCount = engineStatus["learned_pairs"] as? Int ?? engineStatus["learned_count"] as? Int ?? learnedCount
            let result = try await engine.call("learning_examples")
            learnedEdits = (result["examples"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = row["id"] as? Int, let before = row["before"] as? String, let after = row["after"] as? String else { return nil }
                return LearnedEdit(id: id, before: before, after: after)
            }
            await refreshVoiceBank()
        } catch { self.error = error.localizedDescription }
    }

    func refreshVoiceBank() async {
        do {
            let result = try await engine.call("voice_bank_status")
            updatePronunciationLearning(result["pronunciation_learning"])
            guard result["available"] as? Bool != false else {
                voiceBankAvailable = false; voiceClips = []
                voiceBankNote = "素材初篩暫時無法讀取；既有原音仍保留。"
                return
            }
            voiceBankAvailable = true
            voiceBankNote = "平常口述時，自動初篩可用的聲音片段。"
            voiceBankSeconds = result["total_seconds"] as? Double ?? 0
            voiceClips = (result["clips"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = row["id"] as? String, let path = row["path"] as? String,
                      let text = row["text"] as? String, let sourceID = row["source_id"] as? String else { return nil }
                return VoiceClip(id: id, path: path, text: text,
                                 duration: row["duration_seconds"] as? Double ?? 0, sourceID: sourceID)
            }
        } catch {
            voiceBankAvailable = false; voiceClips = []
            voiceBankNote = "素材初篩暫時無法讀取；口述文字仍可使用。"
            pronunciationObservations = []
            pronunciationLearningWarning = "讀法素材暫時無法更新。"
        }
    }

    private func updatePronunciationLearning(_ value: Any?) {
        guard let learning = value as? [String: Any] else {
            pronunciationObservations = []; pronunciationCatalogCount = 0
            pronunciationLearningWarning = nil; return
        }
        pronunciationCatalogCount = learning["catalog_cases"] as? Int ?? 0
        pronunciationLearningWarning = learning["warning"] as? String
        pronunciationObservations = (learning["items"] as? [[String: Any]] ?? [])
            .prefix(32).compactMap(PronunciationObservation.init)
    }

    func playPronunciationEvidence(_ observation: PronunciationObservation) {
        guard !busy, let clip = voiceClips.first(where: { $0.id == observation.latestClipID }) else { return }
        play(clip.path)
    }

    func showMain() {
        guard presentsWindows else { return }
        refreshTypelessPresence()
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first(where: { !($0 is NSPanel) })?.makeKeyAndOrderFront(nil)
    }

    private func showHUD() {
        guard presentsWindows else { return }
        hudDismissTask?.cancel()
        if hud == nil {
            let panel = VoiceHUDPanel(contentRect: NSRect(origin: .zero, size: RecordingHUD.size),
                                styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hidesOnDeactivate = false
            panel.hasShadow = true; panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isMovableByWindowBackground = true
            panel.contentView = NSHostingView(rootView: RecordingHUD(store: self))
            if let screen = NSScreen.main {
                let f = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: f.midX - RecordingHUD.size.width / 2, y: f.minY + 10))
            }
            hud = panel
        }
        // Keep a user's dragged position. Recover only after that display is removed.
        if let panel = hud, !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }), let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - RecordingHUD.size.width / 2, y: f.minY + 10))
        }
        guard let panel = hud else { return }
        hudVisibilityRevision += 1
        let wasVisible = panel.isVisible
        if !wasVisible { panel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.16
            panel.animator().alphaValue = 1
        }
    }

    private func hideHUD() {
        guard let panel = hud else { return }
        hudVisibilityRevision += 1
        let revision = hudVisibilityRevision
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            panel.orderOut(nil); panel.alphaValue = 1; return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self, weak panel] in
            Task { @MainActor in
                guard let self, self.hudVisibilityRevision == revision else { return }
                panel?.orderOut(nil); panel?.alphaValue = 1
            }
        }
    }

    private func showFeedback(_ value: VoiceFeedback, seconds: Double? = 3) {
        feedback = value; showHUD()
        // Actionable failures remain visible until opened or the next action.
        guard let seconds else { return }
        hudDismissTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            guard let self, !self.busy else { return }
            self.hideHUD()
        }
    }

    func undoLastLearnedTerm() {
        guard let edit = lastLearnedEdit else { return }
        forgetAutomaticEdit(edit)
    }

    /// 浮窗「照你上次改的」旁的「忘記」：這次套用的學到的詞，以後都不再自動改。
    func forgetLastAppliedTerms() {
        let ids = Array(Set(lastAppliedLearned.flatMap { $0.sessionIDs })).sorted()
        guard !busy, !ids.isEmpty else { return }
        Task {
            do {
                var latest: Any?
                for id in ids { latest = try await engine.call("forget_automatic_edit", ["id": id])["automatic_learning"] }
                updateAutomaticLearning(latest)
                learningNote = "已忘記這次自動套用的用詞，之後不再自動改。"
                lastAppliedLearned = []
                showFeedback(.forgotten)
            } catch { self.error = error.localizedDescription }
        }
    }

    func recoverFromHUD() {
        if NativePaste.trusted { showPastePalette() }
        else { section = "設定"; showMain() }
        hideHUD()
    }

    func openPastePermissionSettings() {
        // No recording started, so never recover an older passage here.
        section = "設定"
        guard presentsWindows else { return }
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        hideHUD()
    }

    func viewSavedInput() {
        section = "輸入"; showMain(); hideHUD()
    }

    func toggleRecording(fromShortcut: Bool = false, voiceSeed: Bool = false, mode: InputMode = .dictation) {
        guard !hasUnsavedHistory else { showMain(); return }
        if stage == .working { return }
        if stage == .recording { finishRecording(); return }
        activeMode = voiceSeed ? .dictation : mode
        stopWhenRecordingStarts = false
        if !voiceSeed && autoPaste && !inputPermissionAvailable() {
            status = "貼入權限尚未生效，這次還沒開始錄音。請在系統設定重新開啟原聲的輔助使用權限。"
            diagnostics.record("recording_preflight", reason: "paste_permission_unavailable")
            showFeedback(.permissionRequired(status), seconds: nil)
            return
        }
        guard stopEditObservation() else { return }
        refreshStorage()
        if let free = storage.freeBytes, free < VoiceStorageSnapshot.minimumFree {
            error = "Mac 剩餘空間不足 512 MB，這次先不開啟錄音。既有內容都在；釋出空間後可重試，文字整理仍可使用。"
            showMain(); return
        }
        let withinBudget = storage.canKeepNextRecording(budget: Int64(audioBudgetGiB) * 1_073_741_824)
        if voiceSeed && !withinBudget {
            error = "目前無法再保留長稿。請到設定查看聲音素材空間；可以提高素材預算。日常口述仍可轉成文字。"
            showMain(); return
        }
        retainPendingAudio = voiceSeed || (keepAudio && withinBudget)
        recordingForSeed = voiceSeed
        recordingEntryID = UUID()
        player?.stop()
        error = nil; stage = .working; status = "正在啟動麥克風…"
        // The destination is chosen when speech ends, not when it starts.
        // This also works when recording starts here and finishes in another app.
        pasteTarget = nil; pasteAfterRecording = false; deliveryApp = ""
        feedback = .none; lastAppliedTerms = []; lastAppliedLearned = []
        if !voiceSeed { showHUD() }
        diagnostics.record("recording_started", reason: (fromShortcut ? "shortcut" : "in_app") + (activeMode == .dictation ? "" : "_" + activeMode.rawValue))
        let url = data.appendingPathComponent("recordings/\(UUID().uuidString).wav")
        recordedFile = url
        preservePendingOnCancel = false
        streamStepSent = false; streamFailed = false
        let streams = streamWhileSpeaking && !voiceSeed
        let entryForStream = recordingEntryID.uuidString
        generation += 1; let run = generation
        task = Task {
            do {
                if !voiceSeed { sounds.play(.start) }
                try await recorder.start(at: url)
                guard run == generation else { recorder.stop(); return }
                inputDeviceName = Recorder.inputDeviceName
                recordingDeviceName = inputDeviceName
                stage = .recording
                status = voiceSeed ? "照平常的語氣念，每段停一秒。念完按結束錄音。" :
                    (keepAudio && !retainPendingAudio ? "正在聽。素材暫停累積，這次只保留文字。" : "正在聽，再按一次結束。")
                elapsed = 0
                // Recording is already live. Preparing the local recognizer
                // must not delay capture or take focus from the destination.
                if streams {
                    // 邊說邊辨識：每秒請引擎讀新錄到的聲音、在停頓處切段先辨識。
                    // 這個迴圈取代保溫：第一次呼叫就會載好辨識模型（整理模式連改寫模型一起）。
                    dictationPreparation = Task { [weak self] in
                        var announced = false
                        while let self, !Task.isCancelled, self.stage == .recording, self.generation == run {
                            do {
                                self.streamStepSent = true
                                _ = try await self.engine.call("stream_step", ["audio_path": url.path, "mode": self.streamMode,
                                    "source": "microphone", "source_id": entryForStream])
                            } catch {
                                // 取消不算失敗；引擎回報錯誤就停止串流，說完改用整段辨識。
                                if !Task.isCancelled && !(error is CancellationError) {
                                    self.streamFailed = true
                                    self.diagnostics.record("stream_fallback", reason: "step_failed")
                                }
                                return
                            }
                            guard !Task.isCancelled else { return }
                            if !announced { announced = true; self.diagnostics.record("recognizer_ready", reason: "while_recording_streamed") }
                            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
                        }
                    }
                } else {
                dictationPreparation = Task { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled && self.stage == .recording && self.generation == run {
                        do {
                            // 整理口述：趁還在說，把改寫模型也先載好，說完少等幾秒。
                            let wantsRewrite = self.activeMode == .rewrite
                            let ready = try await self.engine.call("prepare_dictation", ["rewrite": wantsRewrite])
                            guard !Task.isCancelled else { return }
                            self.diagnostics.record("recognizer_ready", reason: wantsRewrite && ready["rewrite_ready"] as? Bool == true ? "while_recording_with_rewrite" : "while_recording")
                            try await Task.sleep(nanoseconds: 20_000_000_000)
                        } catch { return } // Normal transcription can still retry.
                    }
                }
                }
                if !voiceSeed { showHUD() }
                meter = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self else { return }
                        self.level = max(0, min(1, (self.recorder.level + 55) / 55))
                        self.elapsed = self.recorder.elapsed
                        if self.elapsed >= Recorder.maximumDuration { self.finishRecording() }
                    }
                }
                if muteOthersWhileRecording && !voiceSeed && !meeting.isActive {
                    muteTask = Task { [weak self] in
                        do { try await Task.sleep(nanoseconds: 260_000_000) } catch { return }
                        guard let self, self.stage == .recording, !self.meeting.isActive else { return }
                        self.outputMute.engage()
                    }
                }
                if stopWhenRecordingStarts { stopWhenRecordingStarts = false; finishRecording() }
            } catch { if !Task.isCancelled { discardPendingRecording(); fail(error) } }
        }
    }

    func finishRecording(successfully: Bool = true) {
        guard stage == .recording, let file = recordedFile else { return }
        dictationPreparation?.cancel(); dictationPreparation = nil
        let duration = recorder.elapsed
        meter?.invalidate(); meter = nil; recorder.stop(); stage = .working
        muteTask?.cancel(); muteTask = nil; outputMute.release()
        if !recordingForSeed { sounds.play(.stop) }
        if !successfully {
            pasteAfterRecording = false; pasteTarget = nil
            let retained = preserveFailedRecording()
            guard !hasUnsavedHistory else { return }
            stage = .idle
            status = retained ? "錄音中斷，原音已保留。可以從最近的輸入重新辨識；這次沒有貼到其他 App。" : "錄音中斷，這次沒有貼到其他 App。請確認麥克風後重試。"
            showFeedback(.issue(status), seconds: nil); return
        }
        if duration < 0.4 { cancelStream(); discardPendingRecording(); status = "錄音太短，再說一次就好。"; stage = .idle; hideHUD(); return }
        pasteAfterRecording = !recordingForSeed && autoPaste
        pasteTarget = pasteAfterRecording ? captureInputTarget() : nil
        deliveryApp = pasteTarget?.appName ?? ""
        diagnostics.record("recording_destination", app: pasteTarget?.bundleID ?? "",
            reason: pasteAfterRecording ? (pasteTarget == nil ? "unavailable_at_stop" : "captured_at_stop") : "save_only")
        finishRecordingFile(file)
    }

    /// 錄音被丟棄時，請引擎清掉這次的串流狀態與為了串流多留的文字模型（不等閒置釋放）。
    /// 使用者按取消會直接停掉引擎行程，狀態一起消失，不用另外送。
    private func cancelStream() {
        guard streamStepSent else { return }
        streamStepSent = false; streamFailed = false
        Task { [engine] in _ = try? await engine.call("stream_cancel", [:]) }
    }

    /// 串流時送給引擎的模式：一般口述照「口述整理方式」，其他照這次的輸入模式。
    private var streamMode: String { activeMode == .dictation ? mode : activeMode.rawValue }

    private func finishRecordingFile(_ file: URL) {
        stage = .working; error = nil
        status = "在這台 Mac 辨識你的話…"
        // 這次錄音有用邊說邊辨識、而且中途沒有失敗，才改叫 stream_finish；用過就清掉，重新辨識走整段。
        let tryStream = streamStepSent && !streamFailed && !recordingForSeed
        let attemptedStream = streamStepSent
        streamStepSent = false; streamFailed = false
        task = Task {
            do {
                let seedRun = recordingForSeed
                let entryID = recordingEntryID
                await learningWrites?.value
                try Task.checkCancellation()
                let curate = seedRun || (retainPendingAudio && autoCurate)
                var transcript: [String: Any] = [:]
                var streamedPolish: [String: Any]?
                if tryStream {
                    do {
                        transcript = try await engine.call("stream_finish", ["audio_path": file.path, "mode": streamMode,
                            "curate_audio": curate, "source_id": entryID.uuidString, "source": "microphone"])
                        if let polished = transcript["polish"] as? [String: Any],
                           transcript["polish_mode"] as? String == streamMode,
                           (activeMode == .dictation && mode == "dictation") || activeMode == .rewrite {
                            streamedPolish = polished
                        }
                    } catch {
                        try Task.checkCancellation()
                        // 串流沒有完成：照原本的整段辨識再跑一次，這次口述不會不見。
                        diagnostics.record("stream_fallback", reason: "finish_failed")
                        transcript = [:]
                    }
                }
                let streamed = transcript["streamed"] as? Bool == true
                if !streamed {
                    transcript = try await engine.call("transcribe", ["audio_path": file.path,
                        "curate_audio": curate,
                        "source_id": entryID.uuidString, "source": seedRun ? "voice_seed" : "microphone"])
                }
                let timing = transcript["timings"] as? [String: Double] ?? [:]
                var counts = timing.mapValues { Int($0 * 1000) }
                if attemptedStream {
                    counts["streamed"] = streamed ? 1 : 0
                    counts["chunks"] = transcript["chunks"] as? Int ?? 0
                    counts["tail_ms"] = Int((transcript["tail_seconds"] as? Double ?? 0) * 1000)
                }
                diagnostics.record("transcription_finished", counts: counts)
                guard !Task.isCancelled else { return }
                let text = transcript["text"] as? String ?? ""
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw VoiceError.message("沒有辨識到說話內容。請確認麥克風，再試一次。")
                }
                if let bank = transcript["voice_bank"] as? [String: Any], bank["requested"] as? Bool == true {
                    let count = bank["accepted_count"] as? Int ?? 0
                    voiceBankNote = count > 0 ? "這次自動留下 \(count) 段候選，原始錄音也保留。" : "這次沒有新增合適片段，原始錄音仍保留。"
                }
                if seedRun {
                    seedTranscript = text
                    entries.removeAll { $0.id == entryID }
                    entries.insert(Entry(id: entryID, raw: text, polished: text, audio: file.path, source: "voice_seed", inputDevice: recordingDeviceName), at: 0)
                    guard persist() else { return }
                    recordedFile = nil
                    await refreshVoiceBank()
                    refreshStorage()
                    _ = try? await engine.call("unload")
                    guard !Task.isCancelled else { return }
                    stage = .idle; recordingForSeed = false
                    status = "開場錄音已存好。" + voiceBankNote
                    return
                }
                raw = text
                switch activeMode {
                case .dictation: await polish(source: "microphone", audio: file, paste: pasteAfterRecording, streamed: streamedPolish)
                case .translate: await translateAndDeliver(audio: file)
                case .ask: await askAndDeliver(audio: file)
                case .rewrite: await rewriteAndDeliver(audio: file, streamed: streamedPolish)
                }
                await refreshVoiceBank()
            } catch {
                if !Task.isCancelled {
                    if case VoiceError.message(let message) = error, message.hasPrefix("沒有辨識到") || message.hasPrefix("沒有聽到聲音") {
                        // 靜音或只有雜音：不留紀錄、不報錯，提示一下就好。
                        discardPendingRecording(); recordingForSeed = false
                        stage = .idle; status = "沒有聽到說話內容。"
                        diagnostics.record("nothing_heard")
                        showFeedback(.nothingHeard, seconds: 2.4)
                        return
                    }
                    let retained = preserveFailedRecording()
                    guard !hasUnsavedHistory else { return }
                    fail(error)
                    if retained { status = "辨識未完成，原始錄音已保留在紀錄，可重新辨識。" }
                }
            }
        }
    }

    private func preserveFailedRecording() -> Bool {
        guard let file = recordedFile, (keepAudio || recordingForSeed || preservePendingOnCancel),
              FileManager.default.fileExists(atPath: file.path) else {
            discardPendingRecording(); return false
        }
        entries.removeAll { $0.id == recordingEntryID }
        entries.insert(Entry(id: recordingEntryID, raw: "", polished: "", audio: file.path,
                             source: recordingForSeed ? "voice_seed_failed" : "recording_failed", inputDevice: recordingDeviceName), at: 0)
        guard persist() else { return false }
        recordedFile = nil; recordingForSeed = false
        refreshStorage()
        return true
    }

    func retryRecording(_ entry: Entry) {
        guard !busy, !hasUnsavedHistory, let path = entry.audio else { return }
        recordedFile = URL(fileURLWithPath: path)
        preservePendingOnCancel = true
        recordingEntryID = entry.id
        recordingDeviceName = entry.inputDevice ?? "來源未記錄"
        retainPendingAudio = true
        recordingForSeed = entry.source == "voice_seed_failed"; pasteAfterRecording = false; pasteTarget = nil
        streamStepSent = false; streamFailed = false
        // No microphone is started: transcribe the retained, completed recording.
        finishRecordingFile(recordedFile!)
    }

    func polishText() {
        guard !busy, !hasUnsavedHistory, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard stopEditObservation() else { return }
        stage = .working; error = nil
        task = Task { await polish(source: "typed", audio: nil, paste: false) }
    }

    /// streamed：邊說邊辨識時引擎已經逐段整理好的結果；有就直接交付，不再呼叫 polish。
    private func polish(source: String, audio: URL?, paste: Bool, streamed: [String: Any]? = nil) async {
        status = "保留意思，整理語句…"
        do {
            await learningWrites?.value
            try Task.checkCancellation()
            let started = ProcessInfo.processInfo.systemUptime
            let result: [String: Any]
            if let streamed { result = streamed } else {
                result = try await engine.call("polish", ["text": raw, "mode": mode, "source": source])
            }
            diagnostics.record("polish_finished", reason: (result["method"] as? String ?? "") + (streamed == nil ? "" : "_streamed"),
                counts: ["elapsed_ms": Int((ProcessInfo.processInfo.systemUptime - started) * 1000)])
            guard !Task.isCancelled else { return }
            lastAppliedTerms = (result["replacements_applied"] as? [[String: Any]] ?? []).compactMap { $0["after"] as? String }
            lastAppliedLearned = AppliedLearnedTerm.from(result["replacements_applied"])
            let note = result["warning"] as? String ?? (result["method"] as? String == "already_clear" ? "原話已經清楚，保留你的說法。" : "整理好了。可以直接用，也可以再改成你的說法。")
            await deliver(result["text"] as? String ?? raw, source: source, audio: audio, paste: paste, note: note)
        } catch {
            guard !Task.isCancelled else { return }
            recoverAfterFailure(source: source, audio: audio, error: error)
        }
    }

    /// 整理口述：把逐字稿交給引擎改寫成通順的書面，貼回原欄位。
    private func rewriteAndDeliver(audio: URL, streamed: [String: Any]? = nil) async {
        status = "整理成書面…"
        do {
            await learningWrites?.value
            try Task.checkCancellation()
            let started = ProcessInfo.processInfo.systemUptime
            let result: [String: Any]
            if let streamed { result = streamed } else {
                result = try await engine.call("polish", ["text": raw, "mode": "rewrite", "source": "microphone"])
            }
            diagnostics.record("polish_finished", reason: (result["method"] as? String ?? "") + (streamed == nil ? "" : "_streamed"),
                counts: ["elapsed_ms": Int((ProcessInfo.processInfo.systemUptime - started) * 1000)])
            guard !Task.isCancelled else { return }
            lastAppliedTerms = (result["replacements_applied"] as? [[String: Any]] ?? []).compactMap { $0["after"] as? String }
            lastAppliedLearned = AppliedLearnedTerm.from(result["replacements_applied"])
            let note = result["warning"] as? String ?? "整理成書面了。原話在紀錄裡。"
            await deliver(result["text"] as? String ?? raw, source: "rewrite", audio: audio, paste: pasteAfterRecording, note: note)
        } catch {
            guard !Task.isCancelled else { return }
            recoverAfterFailure(source: "rewrite", audio: audio, error: error)
        }
    }

    /// 翻譯口述：先做一般整理，再翻成設定的語言，貼回原欄位。
    private func translateAndDeliver(audio: URL) async {
        status = "先整理，再翻譯…"
        do {
            await learningWrites?.value
            try Task.checkCancellation()
            let cleaned = try await engine.call("polish", ["text": raw, "mode": "dictation", "source": "microphone"])
            let sourceText = cleaned["text"] as? String ?? raw
            status = "正在本機翻譯…"
            let result = try await engine.call("translate", ["text": sourceText, "target": translateTarget])
            guard !Task.isCancelled else { return }
            let translated = (result["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !translated.isEmpty else { throw VoiceError.message("這次沒有翻譯結果，原話仍保留在紀錄。") }
            raw = sourceText
            let language = translateTargets.first(where: { $0.0 == translateTarget })?.1 ?? translateTarget
            await deliver(translated, source: "translate", audio: audio, paste: pasteAfterRecording, note: "已翻成\(language)。")
        } catch {
            guard !Task.isCancelled else { return }
            recoverAfterFailure(source: "translate", audio: audio, error: error)
        }
    }

    /// 問答口述：說的話是指令。有選取文字就處理那段文字，沒有就直接回答。
    private func askAndDeliver(audio: URL) async {
        status = "先聽懂你的問題…"
        do {
            await learningWrites?.value
            try Task.checkCancellation()
            let cleaned = try await engine.call("polish", ["text": raw, "mode": "dictation", "source": "microphone"])
            let instruction = cleaned["text"] as? String ?? raw
            let selection = pasteTarget?.expectation.selectedText.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let answer: String
            if askProvider == "claude" {
                status = "交給你的 Claude 想…"
                answer = try await ClaudeAssistant.answer(instruction: instruction, selection: selection)
            } else {
                status = "在這台 Mac 想答案…"
                var args: [String: Any] = ["instruction": instruction]
                if !selection.isEmpty { args["selection"] = selection }
                let result = try await engine.call("ask", args)
                answer = (result["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !Task.isCancelled else { return }
            guard !answer.isEmpty else { throw VoiceError.message("這次沒有得到答案，你的問題仍保留在紀錄。") }
            raw = instruction
            await deliver(answer, source: "ask", audio: audio, paste: pasteAfterRecording, note: selection.isEmpty ? "答案準備好了。" : "已照你說的處理選取的文字。")
        } catch {
            guard !Task.isCancelled else { return }
            recoverAfterFailure(source: "ask", audio: audio, error: error)
        }
    }

    private func deliver(_ text: String, source: String, audio: URL?, paste: Bool, note: String) async {
        output = text; generated = output
        do {
            let retainAudio = (source == "microphone" && retainPendingAudio) || preservePendingOnCancel
            let savedAudio = retainAudio ? audio?.path : nil
            if audio != nil { entries.removeAll { $0.id == recordingEntryID } }
            entries.insert(Entry(id: audio == nil ? UUID() : recordingEntryID, raw: raw, polished: output, audio: savedAudio, source: source, inputDevice: source == "microphone" ? recordingDeviceName : nil), at: 0)
            guard persist() else { return }
            beginEditorSession(origin: entries[0].id.uuidString)
            if !retainAudio, let audio { try? FileManager.default.removeItem(at: audio) }
            recordedFile = nil
            refreshStorage()
            status = note
            if paste {
                status = "正在貼入原本的輸入欄位…"
                let pasteOutcome = await pasteText(output, pasteTarget)
                diagnostics.record("paste_result", app: pasteTarget?.bundleID ?? "", reason: String(describing: pasteOutcome))
                guard !Task.isCancelled else { return }
                switch pasteOutcome {
                case .pasted:
                    status = "已貼回原本的輸入欄位，沒有送出。"
                    sounds.play(.done)
                    observePastedText(output, target: pasteTarget, origin: editorOrigin)
                    if let first = lastAppliedLearned.first {
                        let more = lastAppliedLearned.count > 1 ? " 等 \(lastAppliedLearned.count) 個" : ""
                        showFeedback(.applied(first.after + more), seconds: 4)
                    } else {
                        showFeedback(.delivered, seconds: 1.6)
                    }
                case .unconfirmed: status = "尚未確認貼入，請先查看欄位，避免重複。"; showFeedback(.recovery(status), seconds: nil)
                case .permissionNeeded: status = "文字已備妥，貼上權限需要開啟。"; showFeedback(.recovery(status), seconds: nil)
                case .focusChanged: status = "整理時輸入位置變了，內容已存入最近的輸入。"; showFeedback(.saved(status), seconds: nil)
                case .secureField: status = "目前是密碼欄位，內容已存入最近的輸入。"; showFeedback(.saved(status), seconds: nil)
                case .unavailable: status = "目前沒有可輸入的欄位，內容已存入最近的輸入。"; showFeedback(.saved(status), seconds: nil)
                }
            }
            guard !Task.isCancelled else { return }
            stage = .idle
            if source == "microphone" && keepAudio && !retainAudio {
                status += " 聲音素材暫停累積，本次錄音已清除，文字保留。"
            }
            if !paste { hideHUD() }
        }
    }

    /// 整理、翻譯或回答失敗時，辨識到的原話一定留下來，可以重試。
    private func recoverAfterFailure(source: String, audio: URL?, error: Error) {
        output = raw; generated = raw
        if audio != nil { entries.removeAll { $0.id == recordingEntryID } }
        let retainAudio = keepAudio || preservePendingOnCancel
        entries.insert(Entry(id: audio == nil ? UUID() : recordingEntryID, raw: raw, polished: raw, audio: retainAudio ? audio?.path : nil, source: source, inputDevice: source == "microphone" ? recordingDeviceName : nil), at: 0)
        guard persist() else { return }
        beginEditorSession(origin: entries[0].id.uuidString)
        if !retainAudio, let audio { try? FileManager.default.removeItem(at: audio) }
        recordedFile = nil
        fail(error)
    }

    func learn() {
        guard !busy, !generated.isEmpty, output != generated, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stage = .working; status = "記住你這次的修改…"; error = nil
        task = Task {
            do {
                let result = try await engine.call("learn", ["before": generated, "after": output])
                try Task.checkCancellation()
                learnedCount = result["learned_pairs"] as? Int ?? result["count"] as? Int ?? learnedCount + 1
                generated = output; stage = .idle; status = "已記住。之後整理相似語句時會參考這次修改。"
                await refreshStatus()
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    func copyOutput() { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(output, forType: .string); status = "已複製。" }
    func load(_ entry: Entry) {
        guard !busy, !hasUnsavedHistory, stopEditObservation() else { return }
        raw = entry.raw; output = entry.polished; generated = entry.polished; section = "輸入"
        lastAppliedTerms = []; lastAppliedLearned = []
        beginEditorSession(origin: entry.id.uuidString)
        status = "已開啟這段紀錄；修改會保留，原話仍可對照。"
    }

    private func beginEditorSession(origin: String) {
        editorLearningTask?.cancel(); editorRevision += 1
        editorSession = UUID().uuidString; editorOrigin = origin; editorBaseline = output
    }

    @discardableResult private func stopEditObservation(commitPending: Bool = true) -> Bool {
        dismissPastePalette()
        editObserver.stop(reason: "new_action", finish: commitPending && automaticLearning)
        if commitPending && automaticLearning && editorLearningTask != nil && !editorBaseline.isEmpty &&
            editorBaseline.count <= 4_000 && output.count <= 4_000 &&
            (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true {
            queueAutomaticEdit(id: editorSession, origin: editorOrigin, before: editorBaseline, after: output, source: "app_edit", app: "原聲")
        }
        editorLearningTask?.cancel(); editorLearningTask = nil; editorRevision += 1
        return flushOutputEdits()
    }

    @discardableResult func flushOutputEdits() -> Bool {
        outputHistoryTask?.cancel(); outputHistoryTask = nil
        guard outputHistoryDirty else { return !hasUnsavedHistory }
        guard persist() else { return false }
        outputHistoryDirty = false
        return true
    }

    private func rememberEditedDraft(_ text: String, origin: String) {
        guard let index = entries.firstIndex(where: { $0.id.uuidString == origin }), entries[index].polished != text else { return }
        entries[index].polished = text; outputHistoryDirty = true
        outputHistoryTask?.cancel()
        outputHistoryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
            self?.flushOutputEdits()
        }
    }

    /// Only called from the editable output's Binding, never from model output.
    func editOutput(_ text: String) {
        output = text; editorLearningTask?.cancel(); editorRevision += 1
        rememberEditedDraft(text, origin: editorOrigin)
        guard automaticLearning, !busy, !editorBaseline.isEmpty else { return }
        guard editorBaseline.count <= 4_000, text.count <= 4_000 else {
            learningNote = "長稿修改已保留；自動用詞觀察目前限 4,000 字內。"; return
        }
        let revision = editorRevision, session = editorSession, origin = editorOrigin, before = editorBaseline
        editorLearningTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 1_800_000_000) } catch { return }
            guard let self else { return }
            // Chinese input methods may pause while a candidate is still marked.
            for _ in 0..<60 {
                guard !Task.isCancelled, self.automaticLearning, revision == self.editorRevision, !self.busy else { return }
                let composing = (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() ?? false
                if !composing { break }
                do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
            }
            guard (NSApp?.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true,
                  !Task.isCancelled, revision == self.editorRevision else { return }
            self.editorLearningTask = nil
            self.queueAutomaticEdit(id: session, origin: origin, before: before, after: text, source: "app_edit", app: "原聲")
        }
    }

    /// Restoring the recognizer's draft is a product action, not a new preference.
    func restoreOriginal() {
        guard !busy, !hasUnsavedHistory, stopEditObservation(commitPending: false) else { return }
        output = raw; generated = raw
        rememberEditedDraft(raw, origin: editorOrigin)
        beginEditorSession(origin: editorOrigin)
        learningNote = "已還原原話；這個動作不會加入用詞記憶。"
        status = "已還原原話，可以繼續修改。"
    }

    var currentEntry: Entry? { entries.first { $0.id.uuidString == editorOrigin } }

    private func observePastedText(_ text: String, target: PasteTarget?, origin: String) {
        guard automaticLearning, let target else { return }
        let session = UUID().uuidString
        let app = NSRunningApplication(processIdentifier: target.pid)?.localizedName ?? "原輸入欄位"
        editObserver.onEvent = { [weak self] event, counts in
            self?.diagnostics.record("edit_observer", app: target.bundleID, reason: event, counts: counts)
        }
        var previous = text
        editObserver.start(target: target, inserted: text) { [weak self] revised in
            guard let self, self.automaticLearning, !self.busy else { return }
            self.rememberEditedDraft(revised, origin: origin)
            if origin == self.editorOrigin && self.output == previous { self.output = revised }
            previous = revised
            self.queueAutomaticEdit(id: session, origin: origin, before: text, after: revised, source: "pasted_edit", app: app)
        }
        watchingEdits = editObserver.isActive
    }

    private func queueAutomaticEdit(id: String, origin: String, before: String, after: String, source: String, app: String) {
        let previous = learningWrites
        learningWrites = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.saveAutomaticEdit(id: id, origin: origin, before: before, after: after, source: source, app: app)
        }
    }

    private func saveAutomaticEdit(id: String, origin: String, before: String, after: String, source: String, app: String) async {
        guard automaticLearning, !Task.isCancelled else { return }
        do {
            let result = try await engine.call("observe_edit", ["session_id": id, "origin_id": origin,
                "before": before, "after": after, "source": source, "app": app])
            guard !Task.isCancelled else { return }
            updateAutomaticLearning(result["automatic_learning"])
            let currentTerms = automaticEdits.first(where: { $0.id == id })?.terms ?? []
            diagnostics.record("learning_saved", reason: source, counts: ["active_terms": automaticTerms.count,
                "observed_terms": currentTerms.count, "contextual_terms": currentTerms.filter { $0.contextual }.count])
            if let edit = automaticEdits.first(where: { $0.id == id }), let term = edit.terms.first {
                learningNote = term.state == "active" ? (term.contextual ? "已記住這次改法。遇到相同前後文時會套用，可以隨時忘記。" : "已記住「\(term.after)」。下次口述會套用，可以隨時忘記。") :
                    "已留下「\(term.after)」的修改；再遇到相同修正時核對。"
                if source == "pasted_edit", !busy, term.state == "active" {
                    lastLearnedEdit = edit; showFeedback(.learned(term.after), seconds: 5)
                }
            } else { learningNote = "已更新這次修改；只有可確認的短詞會變成字庫。" }
        } catch {
            diagnostics.record("learning_save_failed", reason: source)
            if !Task.isCancelled { learningNote = "這次用詞修改尚未記住，文字仍保留。" }
        }
    }

    private func updateAutomaticLearning(_ value: Any?) {
        guard let value = value as? [String: Any] else { automaticLearningAvailable = false; return }
        if value["available"] as? Bool == false || value["warning"] is String {
            automaticLearningAvailable = false; automaticTerms = []; automaticEdits = []
            learningNote = value["warning"] as? String ?? "用詞記憶暫時無法讀取，既有檔案仍保留。"
            return
        }
        automaticLearningAvailable = true
        automaticEdits = (value["observations"] as? [[String: Any]] ?? []).compactMap(AutomaticEdit.init)
        automaticTerms = (value["active_terms"] as? [[String: Any]] ?? []).compactMap(AutomaticTerm.init)
    }

    func saveAutomaticLearningPreference() {
        defaults.set(automaticLearning, forKey: "automaticLearning")
        if !automaticLearning { stopEditObservation(commitPending: false) }
        learningNote = automaticLearning ? "短詞修改會自動累積，整段語氣由你決定要不要記住。" : "已暫停新的修改觀察，已記住的詞可以逐筆忘記。"
    }

    func forgetAutomaticEdit(_ edit: AutomaticEdit) {
        guard !busy else { return }
        Task {
            do {
                let result = try await engine.call("forget_automatic_edit", ["id": edit.id])
                updateAutomaticLearning(result["automatic_learning"])
                learningNote = "已忘記這筆修改，這次輸入也不會再把它加回來。"
                if lastLearnedEdit?.id == edit.id {
                    lastLearnedEdit = nil; showFeedback(.forgotten)
                }
            } catch { self.error = error.localizedDescription }
        }
    }

    func acceptAutomaticTerm(_ edit: AutomaticEdit) {
        guard !busy else { return }
        Task {
            do {
                let result = try await engine.call("accept_automatic_term", ["id": edit.id])
                updateAutomaticLearning(result["automatic_learning"])
                learningNote = "已記住這個詞，下次口述會套用。"
            } catch { self.error = error.localizedDescription }
        }
    }

    var latestText: String { output.isEmpty ? (entries.first(where: { !$0.polished.isEmpty })?.polished ?? "") : output }

    private var latestOrigin: String {
        output.isEmpty ? (entries.first(where: { !$0.polished.isEmpty })?.id.uuidString ?? UUID().uuidString) : editorOrigin
    }

    func showPastePalette() {
        guard !busy, !latestText.isEmpty, stopEditObservation() else { return }
        preparedPaste = PreparedPaste(text: latestText, origin: latestOrigin)
        pastePreview = nil
        pasteHint = "先點要輸入的位置，確認下方按鈕上的 App 名稱，再貼上。"
        if pastePalette == nil { pastePalette = PastePalette(store: self) }
        if let screen = NSScreen.main {
            let frame = screen.visibleFrame
            pastePalette?.setFrameOrigin(NSPoint(x: frame.maxX - 414, y: frame.minY + 40))
        }
        pastePalette?.orderFrontRegardless()
        // Hand the workspace back to the destination. Keeping the full review
        // window above other apps defeats the small, nonactivating recovery UI.
        if presentsWindows {
            NSApp.windows.first(where: { !($0 is NSPanel) })?.orderOut(nil)
        }
        destinationTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let draft = self.preparedPaste else { return }
                if !self.busy {
                    self.pastePreview = self.captureInputTarget().map { PastePreview(draft: draft, target: $0) }
                }
                do { try await Task.sleep(nanoseconds: 400_000_000) } catch { return }
            }
        }
        status = "貼上小視窗已開啟。選好欄位，確認 App 名稱後貼上。"
    }

    func dismissPastePalette() {
        destinationTask?.cancel(); destinationTask = nil; pastePreview = nil
        pastePalette?.orderOut(nil)
        preparedPaste = nil
    }

    func pasteFromPalette(_ preview: PastePreview) {
        guard !busy, preparedPaste?.id == preview.draft.id else { return }
        deliverPaste(preview.draft, target: preview.target, fromPalette: true)
    }

    func pasteLatest() {
        guard !busy, !latestText.isEmpty else { return }
        guard stopEditObservation() else { return }
        deliverPaste(PreparedPaste(text: latestText, origin: latestOrigin), target: captureInputTarget(), fromPalette: false)
    }

    private func deliverPaste(_ draft: PreparedPaste, target: PasteTarget?, fromPalette: Bool) {
        // The caller supplies the target captured by the rendered button.
        // Never re-read mutable preview state or silently capture a new field.
        deliveryApp = target?.appName ?? ""
        diagnostics.record("paste_target", app: target?.bundleID ?? "", reason: target == nil ? "unavailable" : "captured")
        stage = .working; status = "貼回準備好的文字…"
        task = Task {
            let outcome = await pasteText(draft.text, target)
            diagnostics.record("paste_result", app: target?.bundleID ?? "", reason: String(describing: outcome))
            guard !Task.isCancelled else { return }
            stage = .idle
            if outcome == .pasted {
                dismissPastePalette()
                status = "已貼回原本的輸入欄位，沒有送出。"
                observePastedText(draft.text, target: target, origin: draft.origin)
                showFeedback(.delivered)
            } else {
                switch outcome {
                case .permissionNeeded:
                    status = "貼上權限尚未生效。請到原聲「設定」開啟輔助使用權限。"
                case .unconfirmed:
                    status = "尚未確認貼入。請先查看欄位，避免重複貼上；文字也保留在剪貼簿。"
                case .focusChanged:
                    status = "輸入位置已改變，這次沒有貼上。請確認下方 App 名稱，再貼一次。"
                default:
                    status = "請先點一下其他 App 裡要輸入的位置，再按下方標示 App 名稱的貼上按鈕。"
                }
                let explanation = status
                if !fromPalette { showPastePalette() }
                status = explanation; pasteHint = explanation
            }
        }
    }

    func importAudio(asReference: Bool = false) {
        guard !busy, !hasUnsavedHistory else { return }
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.audio]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        stage = .working; status = "正在本機讀取音檔…"; error = nil
        task = Task {
            do {
                let result = try await engine.call("transcribe", ["audio_path": url.path])
                try Task.checkCancellation()
                let text = result["text"] as? String ?? ""
                if asReference {
                    referenceAudio = url.path; referenceText = text; stage = .idle
                    saveReference(); status = "參考聲音已準備好，請核對逐字稿。"
                } else {
                    raw = text
                    await polish(source: "imported", audio: nil, paste: false)
                }
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    func useSample(_ entry: Entry) {
        guard let path = entry.audio else { return }
        referenceAudio = path; referenceText = entry.raw; saveReference(); status = "已選用這段原始錄音，請核對逐字稿。"
    }

    func useClip(_ clip: VoiceClip) {
        guard !busy else { return }
        referenceAudio = clip.path; referenceText = clip.text; saveReference()
        status = "已選用這段候選；先試聽像不像，再使用。"
    }

    func saveReference() {
        defaults.set(referenceAudio, forKey: "referenceAudio")
        defaults.set(referenceText, forKey: "referenceText")
    }

    func synthesize() {
        guard !busy, !referenceAudio.isEmpty, !referenceText.isEmpty, !narration.isEmpty else { return }
        refreshStorage()
        if let free = storage.freeBytes, free < VoiceStorageSnapshot.minimumFree {
            error = "Mac 剩餘空間不足，先釋出空間再製作旁白。文字與參考音都保留。"; return
        }
        stage = .working; status = "在這台 Mac 製作旁白，首次載入會稍久…"; error = nil; saveReference()
        let path = data.appendingPathComponent("exports/旁白-\(Int(Date().timeIntervalSince1970)).wav").path
        task = Task {
            do {
                let result = try await engine.call("synthesize", ["text": narration, "reference_audio": referenceAudio,
                    "reference_text": referenceText, "output_path": path, "use_pronunciation_preferences": usePronunciationPreferences])
                guard !Task.isCancelled else { return }
                narrationFile = result["audio_path"] as? String ?? path
                refreshStorage()
                _ = try? await engine.call("unload")
                guard !Task.isCancelled else { return }
                stage = .idle; status = "旁白已完成。請試聽口音、停頓與像不像你。"
            } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    func play(_ path: String) {
        do { player?.stop(); player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path)); player?.play() }
        catch { self.error = error.localizedDescription }
    }

    func reveal(_ path: String) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
    func exportProfile() {
        guard !busy else { return }
        Task {
            do {
                let result = try await engine.call("export_profile")
                if let path = result["path"] as? String { reveal(path); status = "已匯出明確修改，之後的內容工作流可以參考這份語氣包。" }
            } catch { self.error = error.localizedDescription }
        }
    }
    func forget(_ edit: LearnedEdit) {
        guard !busy else { return }
        Task {
            do { _ = try await engine.call("forget_learning", ["id": edit.id]); await refreshStatus(); status = "已忘記這次修改。" }
            catch { self.error = error.localizedDescription }
        }
    }
    func removeEntry(_ entry: Entry) {
        guard !busy, !hasUnsavedHistory else { return }
        stage = .working
        task = Task { do {
            let relatedPaths = voiceClips.filter { $0.sourceID == entry.id.uuidString }.map(\.path)
            _ = try await engine.call("forget_voice_source", ["source_id": entry.id.uuidString])
            try Task.checkCancellation()
            if let audio = entry.audio {
                let url = URL(fileURLWithPath: audio).standardizedFileURL
                let base = data.appendingPathComponent("recordings").standardizedFileURL.path + "/"
                if url.path.hasPrefix(base), FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                }
                if referenceAudio == audio { referenceAudio = ""; referenceText = ""; saveReference() }
            }
            if relatedPaths.contains(referenceAudio) { referenceAudio = ""; referenceText = ""; saveReference() }
            entries.removeAll { $0.id == entry.id }
            guard persist() else { return }
            stage = .idle
            status = "已移除紀錄與衍生片段；原始錄音移到垃圾桶，可還原。"
            await refreshVoiceBank()
            refreshStorage()
        } catch { if !Task.isCancelled { fail(error) } } }
    }
    func cancel() {
        stopEditObservation(commitPending: false)
        learningWrites?.cancel(); hudDismissTask?.cancel()
        fnDelayTask?.cancel(); stopWhenRecordingStarts = false
        muteTask?.cancel(); muteTask = nil; outputMute.release()
        generation += 1; task?.cancel(); dictationPreparation?.cancel(); dictationPreparation = nil
        recorder.stop(); meter?.invalidate(); meter = nil; engine.stop()
        discardPendingRecording()
        refreshStorage()
        stage = .idle; recordingForSeed = false; status = "已取消，已有文字仍保留。"; hideHUD()
    }
    func shutdown() {
        shortcut.stop(); pasteShortcut.stop(); translateShortcut.stop(); askShortcut.stop()
        inputMonitor.stop(); cancel(); outputMute.release(); player?.stop()
        meeting.shutdown()
    }
    func refreshStorage() { storage = VoiceStorageSnapshot.measure(at: data) }
    func saveAudioBudget() {
        defaults.set(audioBudgetGiB, forKey: "audioBudgetGiB")
        refreshStorage()
    }
    func savePronunciationPreference() { defaults.set(usePronunciationPreferences, forKey: "usePronunciationPreferences") }
    private func discardPendingRecording() {
        if let file = recordedFile {
            if !preservePendingOnCancel { try? FileManager.default.removeItem(at: file) }
            recordedFile = nil
        }
        preservePendingOnCancel = false
    }
    private func fail(_ error: Error) {
        refreshStorage()
        self.error = error.localizedDescription; status = "這一步沒有完成，已保留可用的內容。"; stage = .idle
        showFeedback(.issue(error.localizedDescription), seconds: nil)
    }
    func retryHistorySave() {
        guard !busy, hasUnsavedHistory else { return }
        let recovery = historyRecovery
        if let recovery, !recovery.keepAudio,
           let index = entries.firstIndex(where: { $0.id == recordingEntryID }) { entries[index].audio = nil }
        guard persist() else { return }
        recordedFile = nil; preservePendingOnCancel = false
        historyRecovery = nil
        error = nil; status = "紀錄已存好，可以繼續了。"
        feedback = .none; hudDismissTask?.cancel(); hideHUD()
        if let recovery, !recovery.keepAudio {
            do { try FileManager.default.removeItem(at: recovery.file) }
            catch { self.error = "文字已存好，但暫存錄音尚未清除；可在設定查看聲音檔案。" }
        }
        refreshStorage()
    }

    @discardableResult private func persist() -> Bool {
        do {
            try LocalHistory.save(entries, to: data.appendingPathComponent("history.json"))
            hasUnsavedHistory = false
            return true
        } catch {
            // A failed write must never permit disposal of the only audio copy.
            if let file = recordedFile, FileManager.default.fileExists(atPath: file.path) {
                preservePendingOnCancel = true
                if let index = entries.firstIndex(where: { $0.id == recordingEntryID }) {
                    if historyRecovery == nil { historyRecovery = (file, entries[index].audio != nil) }
                    entries[index].audio = file.path
                }
            }
            hasUnsavedHistory = true; stage = .idle
            self.error = "紀錄尚未寫入磁碟，這次內容仍在原聲裡，原始錄音不會清除。請先釋出空間或檢查資料夾，再按「重試儲存」。"
            status = "尚未存好，請先重試儲存；不要關閉原聲。"
            showFeedback(.issue(status), seconds: nil)
            return false
        }
    }
}
