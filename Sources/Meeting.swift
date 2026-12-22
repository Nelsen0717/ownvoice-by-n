import AppKit
import SwiftUI

/// 會議錄音：連按兩下右 ⌘（或選單列）開始、再連按兩下結束；錄音核心在 meeting/core。
/// 結束後另開一個低優先權的本機行程整理（不用口述那個引擎行程），整理完在右上角出一個小面板，用滑鼠點要貼什麼。
/// 每一場的錄音、逐字稿、重點都留在 ~/Library/Application Support/OwnVoice/meetings/<時間>/。
@MainActor
final class MeetingController: ObservableObject {
    enum Phase: Equatable { case idle, starting, recording, stopping }

    /// 整理好面板上的三個貼入選項（第四個按鈕是「關閉」）。
    enum Choice: Int, CaseIterable {
        case highlights = 1, transcript = 2, both = 3
        var title: String {
            switch self { case .highlights: return "貼重點"; case .transcript: return "貼逐字稿"; case .both: return "兩個都貼" }
        }
        var fileName: String {
            switch self { case .highlights: return "重點.md"; case .transcript: return "逐字稿.md"; case .both: return "會議記錄.md" }
        }
    }

    /// App 對每一場的處理狀態，寫在該場資料夾的 app-process.json（不動錄音核心的 session.json）。
    /// interrupted：原聲錄到一半當掉，正在問使用者要不要接著錄（還沒排去整理）。
    enum FolderStatus: String { case queued, running, done, failed, tooShort = "too_short", interrupted }

    static let minimumSeconds: TimeInterval = 10
    static let statusFile = "app-process.json"
    static let logFile = "process.log"
    /// 跟 engine/meeting_process.py 一致：整理行程拿著這個檔的 flock，結束碼 75 代表已經有別的行程在整理這場。
    nonisolated static let processingLockFile = ".processing.lock"
    nonisolated static let busyExitCode: Int32 = 75

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var processingFolder: URL?
    @Published private(set) var queue: [URL] = []
    /// 最近一場整理好的（有會議記錄.md；「最近」看 session.json 的 started_at），選單列「貼上最近一場會議記錄…」用。
    @Published private(set) var latestReady: URL?
    /// 最近一場的資料夾（不論整理成功與否），「在 Finder 顯示」用。
    @Published private(set) var latestFolder: URL?
    /// 浮窗上的一次性提示；nil 表示沒有。
    @Published private(set) var notice: String?
    @Published private(set) var micProblem: String?
    // 整理好面板：開著時是哪一場、多長；點了一個按鈕就收起來（不會貼兩次）。
    @Published private(set) var readyFolder: URL?
    @Published private(set) var readyLength = ""
    /// 面板上擬的名字讀進來之前的任務（換一場或關掉就取消）。
    private var readyTitleTask: Task<Void, Never>?
    /// 替這一場擬名字（測試換成假的）。預設只在真的有視窗時才去問引擎。
    lazy var readyTitleSuggestion: (URL) async -> String? = { [weak self] folder in
        guard let self, self.presentsWindows else { return nil }
        return await MeetingTitleHabit.suggestion(folder: folder, commands: self.liveCommands)
    }
    /// 把名字交給記錄庫寫進這一場（測試換成假的）。記錄庫會先重讀這一場有沒有已經被使用者命名、再走跟記錄頁改標題同一條路
    /// （可復原、清單與記錄頁跟著更新）；通知發出去沒有人接就是失敗。
    lazy var setReadyTitle: (URL, String) async -> MeetingTitleAccept = { folder, title in
        await withCheckedContinuation { continuation in
            let request = MeetingTitleAcceptRequest(folder: folder, title: title) { continuation.resume(returning: $0) }
            NotificationCenter.default.post(name: .meetingTitleAccept, object: request)
            if !request.handled { continuation.resume(returning: .failed) }
        }
    }
    @Published private(set) var pasting = false
    /// 整理好面板上擬的名字（還沒命名的場次才有；nil＝不多那一行）。只是擬的：按了「用這個名字」才真的寫進去。
    @Published private(set) var readySuggestion: String?
    /// 按過「用這個名字」：同一顆按鈕換成「已命名」。
    @Published private(set) var readyNamed = false
    /// 上一次按「用這個名字」沒寫成功：同一顆按鈕換成「沒寫成功，再點一次」，仍然可以點。
    @Published private(set) var readyFailed = false
    /// 正在等引擎寫名字的那一場（不進畫面：等的時候按鈕上的字不變）。
    private var readyAccepting: URL?
    /// 上次錄到一半當掉的那一場：問要不要接著錄。不回答就一直等，不會自己開始錄。
    @Published private(set) var resumeOffer: URL?
    @Published private(set) var resumeOfferLength = ""
    /// 當掉多久以內才問要不要接著錄（更久以前的就照常整理）；測試可以改。
    var resumeWindow: TimeInterval = 30 * 60

    let data: URL
    let root: URL
    var meetingsDirectory: URL { data.appendingPathComponent("meetings", isDirectory: true) }
    /// 外部的排隊工具看這個檔案判斷「現在在錄會議，別搶晶片」。
    var lockURL: URL { data.appendingPathComponent("meeting-recording.lock") }

    var isActive: Bool { phase != .idle }
    var isRecording: Bool { phase == .recording || phase == .starting }

    // 由 VoiceStore 接上：抓游標、貼文字、口述是否進行中、錄音開始／結束、提示音、流程診斷。
    var captureTarget: () -> PasteTarget? = { nil }
    var paste: (String, PasteTarget?) async -> PasteOutcome = { _, _ in .unavailable }
    var dictationBusy: () -> Bool = { false }
    /// 開始與結束會議錄音的快捷鍵說法（「連按兩下右 ⌘」）；沒有快捷鍵時是空字串，提示就不提。
    var shortcutHint: () -> String = { "" }
    var recordingChanged: (Bool) -> Void = { _ in }
    var playCue: (VoiceSounds.Cue) -> Void = { _ in }
    /// 整理好面板的「打開記錄」：打開主視窗、跳到這一場的記錄頁（VoiceStore 接上）。
    var openRecord: (URL) -> Void = { _ in }
    var record: (String, String) -> Void = { _, _ in }
    /// 放進剪貼簿（沒有輸入位置、或沒有直接貼成時用）；測試可換成假的。
    var copy: (String) -> Void = { text in
        let board = NSPasteboard.general
        board.clearContents(); board.setString(text, forType: .string)
    }
    /// 開整理行程；測試可換成假的。
    lazy var launch: (URL) throws -> Process = { [unowned self] folder in try self.launchProcessing(folder) }

    private let presentsWindows: Bool
    private var session: MeetingRecordingSession?
    private var timer: Timer?
    private var running: Process?
    private var shuttingDown = false
    private var noticeTask: Task<Void, Never>?
    private var indicator: NSPanel?
    /// 錄音條被拖到哪記在這裡（測試可換成暫時的）。
    var indicatorDefaults: UserDefaults = .standard
    private var readyPanel: NSPanel?
    private var resumePanel: NSPanel?
    private var readyTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    /// 錄音中記下線上會議 App 顯示的「誰在講話」（只記錄，這一版還不拿來用）。
    private var speakerWatch: MeetingSpeakerWatch?
    /// 開會中：錄音條停一下才點得到、點了展開的會議面板（MeetingLivePanel.swift）。
    let live: MeetingLivePresenter
    /// 會議面板的使用者動作送去哪裡：meeting_names.py 的 live-* 指令（測試換成假的）。
    lazy var liveCommands: MeetingCommandRunning = { var c = EngineMeetingCommands(root: root, data: data); c.timeout = 15; return c }()
    /// 會議面板背後的資料來源。
    lazy var liveSource: (URL, Date) -> MeetingLiveSource = { [unowned self] folder, started in
        CommandMeetingLiveSource(folder: folder, startedAt: started, commands: self.liveCommands)
    }
    // 會議中辨識（MeetingLive.swift）：總開關、口述閒了多久、怎麼呼叫引擎。由 VoiceStore 接上。
    var liveEnabled: () -> Bool = { false }
    var liveSmallMemory = false
    var dictationIdleFor: () -> TimeInterval? = { .infinity }
    var engineCall: (String, [String: Any]) async throws -> [String: Any] = { _, _ in throw VoiceError.message("沒有接上本機引擎") }
    lazy var makeLiveTransport: () -> MeetingLiveTransport = { [unowned self] in
        EngineLiveTransport(call: { [weak self] op, args in
            guard let self else { throw VoiceError.message("原聲已經結束") }
            return try await self.engineCall(op, args)
        })
    }
    /// 這一場的排程（只在總開關開著、錄音中存在）。
    var liveScheduler: MeetingLiveScheduler?
    private var liveConditions: MeetingLiveConditions?

    init(root: URL, data: URL, presentsWindows: Bool) {
        self.root = root
        self.data = data
        self.presentsWindows = presentsWindows
        live = MeetingLivePresenter(windows: presentsWindows)
        live.indicatorFrame = { [weak self] in self?.indicator?.isVisible == true ? self?.indicator?.frame : nil }
        live.indicatorScreen = { [weak self] in self?.indicator?.screen ?? NSScreen.main }
        // 平常點得穿過去；滑鼠停一下才點得到
        live.setClickable = { [weak self] clickable in self?.indicator?.ignoresMouseEvents = !clickable }
        live.record = { [weak self] event, detail in self?.record(event, detail) }
        nextKind = MeetingKind.loadChoice(data: data)
    }

    // MARK: - 啟動時：收尾上一次

    /// App 啟動時呼叫：清掉沒人用的鎖檔、修好上次當掉沒收尾的錄音、把整理到一半的場次排回去。
    func activate() {
        watchWake()
        try? FileManager.default.createDirectory(at: meetingsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let busyElsewhere = clearStaleLock()
        // 另一個原聲正在錄、但讀不出是哪個資料夾：分不出哪一場是真的當掉，這次啟動不修、不問，等那邊錄完。
        let unsure = busyElsewhere == ""
        if unsure { record("meeting_recovery_skipped_busy", "") }
        func busy(_ folder: URL) -> Bool { unsure || folder.standardizedFileURL.path == busyElsewhere }
        var interrupted: [URL] = []
        // 修檔頭會改到錄音檔的修改時間，所以「最後一次錄到東西」要在修之前先記下來。
        var lastActive: [String: Date] = [:]
        for folder in MeetingRecovery.unfinishedSessions(in: meetingsDirectory) where !busy(folder) {
            if let d = Self.lastTimelineWrite(folder) { lastActive[folder.standardizedFileURL.path] = d }
            do {
                _ = try MeetingRecovery.recover(folder)
                let seconds = MeetingRecordingSession.recordedSeconds(in: folder)
                record("meeting_recovered", "\(Int(seconds))s")
                interrupted.append(folder)
            } catch {
                writeStatus(folder, .failed, error: "上次沒收尾的錄音修不好：\(error)")
            }
        }
        // 上次問了還沒回答就關掉原聲的，也一起看。
        interrupted += folders().filter { readStatus($0) == .interrupted && !interrupted.contains($0) && !busy($0) }
        // 只問最近當掉的那一場（而且在 resumeWindow 之內、真的有錄到東西）；其餘照常整理。
        let offer = Self.resumeCandidate(interrupted.map { folder in
            (folder, MeetingRecordingSession.recordedSeconds(in: folder), lastActive[folder.standardizedFileURL.path] ?? Self.lastTimelineWrite(folder))
        }, now: Date(), window: resumeWindow)
        for folder in interrupted where !Self.same(offer, folder) { settleInterrupted(folder) }
        if let offer { offerResume(offer) }
        for folder in folders() where !busy(folder) {
            if let status = readStatus(folder), status == .queued || status == .running { enqueue(folder) }
        }
        refreshLatest()
    }

    /// 要不要問「接著錄」：有錄到東西（至少 1 秒）、讀得到時間軸的最後寫入時間、而且在現在之前 window 秒之內。
    /// 時間軸讀不到（很舊的格式）或時間在未來（系統時間被往回調）都是拿不準：不問，照舊整理。多場符合時問最近的那一場。
    nonisolated static func resumeCandidate(_ candidates: [(URL, TimeInterval, Date?)], now: Date, window: TimeInterval) -> URL? {
        candidates.compactMap { folder, recorded, last -> (URL, Date)? in
            guard recorded >= 1, let last else { return nil }
            let age = now.timeIntervalSince(last)
            return age >= 0 && age <= window ? (folder, last) : nil
        }.max { $0.1 < $1.1 }?.0
    }

    /// 時間軸檔（錄音中每秒都寫，修檔頭不會動到）最後一次寫入的時間；沒有時間軸就是 nil。
    nonisolated static func lastTimelineWrite(_ folder: URL) -> Date? {
        let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return items.filter { $0.lastPathComponent.hasSuffix(".timeline.jsonl") && !$0.lastPathComponent.hasPrefix("_") }
            .compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }

    /// 不接著錄的中斷場次：照常排去整理（太短的不整理）。
    private func settleInterrupted(_ folder: URL) {
        if MeetingRecordingSession.recordedSeconds(in: folder) < Self.minimumSeconds { writeStatus(folder, .tooShort) }
        else { writeStatus(folder, .queued) }
    }

    // MARK: - 當掉後接著錄

    private func offerResume(_ folder: URL) {
        writeStatus(folder, .interrupted)
        resumeOffer = folder
        resumeOfferLength = "已錄 " + Self.spoken(MeetingRecordingSession.recordedSeconds(in: folder))
        record("meeting_resume_offered", "")
        guard presentsWindows else { return }
        if resumePanel == nil { resumePanel = MeetingResumePanel(controller: self) }
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            resumePanel?.setFrameOrigin(NSPoint(x: f.maxX - MeetingResumePanel.size.width - 16, y: f.maxY - MeetingResumePanel.size.height - 16))
        }
        resumePanel?.orderFrontRegardless()
    }

    private func closeResumeOffer() {
        resumePanel?.orderOut(nil)
        resumeOffer = nil
        resumeOfferLength = ""
    }

    /// 「接著錄」：同一個資料夾、下一段檔名，整理時拼回一場。
    func acceptResume() {
        guard phase == .idle, let folder = resumeOffer else { return }
        closeResumeOffer()
        record("meeting_resume_accepted", "")
        let s = MeetingRecordingSession(resuming: folder, lockURL: lockURL)
        s.kind = MeetingKind.read(folder).rawValue
        begin(s, resumed: true)
    }

    /// 「不用，直接整理」：照一般當掉的場次處理。
    func declineResume() {
        guard let folder = resumeOffer else { return }
        closeResumeOffer()
        record("meeting_resume_declined", "")
        settleInterrupted(folder)
        if readStatus(folder) == .queued { enqueue(folder) }
    }

    /// 回傳另一個還活著的行程正在錄的資料夾（不能當成當掉的錄音去修）；沒有就是 nil。
    private func clearStaleLock() -> String? {
        guard FileManager.default.fileExists(atPath: lockURL.path) else { return nil }
        let info = (try? Data(contentsOf: lockURL)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        if let pid = info?["pid"] as? Int, pid != Int(getpid()), kill(pid_t(pid), 0) == 0 {
            // 另一個還活著的行程正在錄：不動它的鎖。
            record("meeting_lock_other_process", "")
            return (info?["directory"] as? String).map { URL(fileURLWithPath: $0).standardizedFileURL.path } ?? ""
        }
        // 寫鎖的原聲已經不在（當掉、被強制結束）或內容讀不懂：是舊的。
        try? FileManager.default.removeItem(at: lockURL)
        return nil
    }

    private func folders() -> [URL] {
        let items = (try? FileManager.default.contentsOfDirectory(at: meetingsDirectory, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// 「最近一場」看每一場 session.json 的 started_at（同一秒開的第二場資料夾名是 -2，照名字排會排錯）。
    private func refreshLatest() {
        let all = folders().sorted { Self.startedAt($0) < Self.startedAt($1) }
        latestFolder = all.last
        latestReady = all.last { FileManager.default.fileExists(atPath: $0.appendingPathComponent("會議記錄.md").path) }
        latestFailed = latestFolder.map { readStatus($0) == .failed } ?? false
    }

    /// 選單列「重新整理最近一場會議」：把整理失敗（含等太久放棄）的最近一場排回去重跑。
    func reprocessLatest() {
        guard let folder = latestFolder, readStatus(folder) == .failed else { return }
        lockWaitSince[folder.path] = nil
        writeStatus(folder, .queued)
        latestFailed = false
        record("meeting_process_manual_retry", "")
        enqueue(folder)
    }

    /// 指定的那一場現在排不排得進去重新整理（不動任何東西）：按確認的當下拿來再檢查一次。
    func reprocessState(_ folder: URL) -> MeetingReprocess {
        if Self.same(processingFolder, folder) { return .processing }
        if queue.contains(where: { Self.same($0, folder) }) { return .alreadyQueued }
        if phase != .idle, Self.same(latestFolder, folder) { return .recording }
        return .queued
    }

    /// 會議記錄頁「重新整理一次」「再試一次」：指定的那一場排回去重跑（錄音中、整理中、已在排隊的不動）。
    /// 回傳實際發生了什麼，畫面照實講。
    @discardableResult
    func reprocess(_ folder: URL) -> MeetingReprocess {
        let state = reprocessState(folder)
        guard state == .queued else { return state }
        lockWaitSince[folder.path] = nil
        writeStatus(folder, .queued)
        if Self.same(latestFolder, folder) { latestFailed = false }
        record("meeting_process_manual_retry", "page")
        enqueue(folder)
        return .queued
    }

    /// 該場開始的時間；session.json 讀不到就用資料夾建立時間。
    nonisolated static func startedAt(_ folder: URL) -> Date {
        if let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = obj["started_at"] as? String, let date = ISO8601DateFormatter().date(from: raw) { return date }
        return (try? folder.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
    }

    /// 該場錄了多久（session.json 的 seconds），面板上顯示用。
    nonisolated static func length(_ folder: URL) -> TimeInterval? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return (obj["seconds"] as? NSNumber)?.doubleValue
    }

    // MARK: - 開始／結束

    /// 開始或結束。沒指定種類就照會議頁上目前選的（nextKind）：按鈕、快捷鍵、選單列三個入口開始的都一樣。
    func toggle(kind: MeetingKind? = nil) {
        switch phase {
        case .idle: startAction(kind ?? nextKind)
        case .recording: stopAction()
        case .starting, .stopping: return
        }
    }

    /// 開始與結束真正做事的那一步（就是 start／stop）；測試換成記錄呼叫的假的，不開麥克風。
    lazy var startAction: (MeetingKind) -> Void = { [unowned self] kind in self.start(kind: kind) }
    lazy var stopAction: () -> Void = { [unowned self] in self.stop() }

    /// 測試與出圖用：不開麥克風，只把畫面看到的狀態換成指定的樣子。只在沒有視窗、沒有真的在錄時有效。
    func preview(phase: Phase, elapsed: TimeInterval = 0, kind: MeetingKind? = nil) {
        guard !presentsWindows, session == nil else { return }
        self.phase = phase
        self.elapsed = elapsed
        recordingKind = phase == .idle ? nil : (kind ?? .meeting)
    }

    /// 快捷鍵（連按兩下右 ⌘）來的切換。跟選單列一樣開始或結束；正在開始或結束的那一兩秒不切換，
    /// 但一定講一聲，不讓他以為沒按到而再按一次。開始的種類照會議頁上目前選的。
    func toggleFromShortcut() { requestToggle(kind: nextKind, event: "meeting_shortcut_wait") }

    /// 主視窗會議頁的「開始錄會議／結束錄音」：跟快捷鍵走同一條路（同一個開始、同一個結束、正在開始或結束時一樣只講一聲）。
    /// 多一道：上一下按下去不到 buttonDebounce 秒的第二下不算——實機上滑鼠連點兩下不會「開了又馬上關掉」。
    func toggleFromButton(kind: MeetingKind, now: Date = Date()) {
        if let last = lastButtonPress, now.timeIntervalSince(last) < buttonDebounce, now >= last {
            record("meeting_button_ignored", "double_click")
            holdButton()
            return
        }
        lastButtonPress = now
        requestToggle(kind: kind, event: "meeting_button_wait")
    }

    /// 按鈕連點兩下時，第二下要隔多久才算（秒）；測試可以改。
    var buttonDebounce: TimeInterval = 0.4
    private var lastButtonPress: Date?
    /// 按鈕被擋下（連點太快）時，按鈕上短暫顯示「稍等一下」；同一顆按鈕只換字，不換元件。
    @Published private(set) var buttonHeld = false
    private var holdTask: Task<Void, Never>?
    var buttonHoldSeconds: TimeInterval = 0.8

    private func holdButton() {
        buttonHeld = true
        holdTask?.cancel()
        let wait = UInt64(max(0, buttonHoldSeconds) * 1_000_000_000)
        holdTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            guard !Task.isCancelled else { return }
            self?.buttonHeld = false
        }
    }

    private func requestToggle(kind: MeetingKind, event: String) {
        switch phase {
        case .idle, .recording: toggle(kind: kind)
        case .starting:
            show("會議錄音正在開始，稍等一下", seconds: 2.5)
            record(event, "starting")
        case .stopping:
            show("會議錄音正在結束，稍等一下", seconds: 2.5)
            record(event, "stopping")
        }
    }

    /// 開始與結束的提示音連響兩聲（口述只響一聲），一聽就知道是會議錄音、不是口述。
    private func playDoubleCue(_ cue: VoiceSounds.Cue) {
        playCue(cue)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            self?.playCue(cue)
        }
    }

    /// 開始時的一句話：順便教怎麼結束。
    var startedLine: String {
        let hint = shortcutHint()
        return hint.isEmpty ? "會議錄音開始了" : "會議錄音開始了　要結束就再\(hint)"
    }

    func start(kind: MeetingKind = .meeting) {
        guard phase == .idle else { return }
        // 用一般方式開新的一場：上一場中斷的就不接了，照常排去整理。
        if resumeOffer != nil { declineResume() }
        try? FileManager.default.createDirectory(at: meetingsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let s = MeetingRecordingSession(baseDirectory: meetingsDirectory, lockURL: lockURL)
        s.kind = kind.rawValue
        begin(s, resumed: false)
    }

    /// 會議頁上選的「下一場是什麼」（第一次是會議）。選過就記住（存在資料目錄的一個小檔，只存 meeting 或 talk 這個選項），
    /// 開始之後、開始失敗、下次打開都不跳回預設。
    @Published var nextKind: MeetingKind = .meeting {
        didSet { if nextKind != oldValue { MeetingKind.saveChoice(nextKind, data: data) } }
    }
    /// 正在錄的這一場是哪一種（接著錄的照第一段寫的）；沒在錄是 nil。
    @Published private(set) var recordingKind: MeetingKind?

    private func begin(_ s: MeetingRecordingSession, resumed: Bool) {
        session = s
        recordingKind = MeetingKind(rawValue: s.kind) ?? .meeting
        // 有會議面板時，錄音自己停下也先留著鎖：面板上還沒送出去的動作送完才放（tick 裡收尾）
        s.keepLockOnAutoStop = presentsWindows
        phase = .starting
        elapsed = 0; micProblem = nil
        recordingChanged(true)
        playDoubleCue(.start)
        show(resumed ? "接著錄上一場會議了" : startedLine, seconds: 3.5)
        record(resumed ? "meeting_resumed" : "meeting_started", "")
        Task {
            await s.start()
            guard session === s else { return }
            if s.state != .recording {
                // 連資料夾都建不起來（例如磁碟滿）：沒有開始。
                phase = .idle; session = nil; recordingKind = nil; recordingChanged(false)
                show("會議錄音沒有開始：\(s.stoppedReason ?? "原因不明")", seconds: 6)
                record("meeting_start_failed", "")
                if resumed {
                    // 接不上也不能讓上一場卡著：照常整理已經錄到的部分。
                    settleInterrupted(s.directory)
                    if readStatus(s.directory) == .queued { enqueue(s.directory) }
                }
                refreshLatest()
                return
            }
            phase = .recording
            latestFolder = s.directory
            startSpeakerWatch(s.directory)
            startLive(s.directory)
            if let error = s.micError { micProblem = error; show("麥克風沒在錄（\(error)），電腦聲音照常錄", seconds: 6) }
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        }
    }

    /// 錄音條開始看滑鼠（只在錄音中、只在有畫面時）；面板的資料從這一場開始。
    /// 會議中辨識：總開關開著才建排程（關著時一個指令都不送、什麼都不聽）。
    func startLive(_ directory: URL) {
        let started = Self.startedAt(directory)
        let when = started == .distantPast ? Date() : started
        let on = liveEnabled()
        if presentsWindows {
            let store = MeetingLiveStore(source: liveSource(directory, when), startedAt: when)
            if !on { store.receive(MeetingLiveFeed(mode: .off, note: .some(MeetingLiveSwitch.panelNote(smallMemory: liveSmallMemory)))) }
            live.recordingStarted(store)
        }
        guard on else { return }
        let scheduler = MeetingLiveScheduler(folder: directory, transport: makeLiveTransport())
        let conditions = MeetingLiveConditions()
        conditions.start()
        liveConditions = conditions
        scheduler.pause = { conditions.current }
        scheduler.dictationIdleFor = { [weak self] in self?.dictationIdleFor() ?? .infinity }
        scheduler.enabled = { [weak self] in self?.liveEnabled() ?? false }
        scheduler.record = { [weak self] event, detail in self?.record(event, detail) }
        scheduler.deliver = { [weak self] feed in self?.live.store?.receive(feed) }
        liveScheduler = scheduler
        scheduler.begin()
    }

    /// 錄音已經收好之後：送 stop（最多等 2 秒，卡住也照樣往下），再排去整理。
    func settleLive(_ scheduler: MeetingLiveScheduler?, thenProcess folder: URL?) async {
        if let scheduler { await scheduler.end() }
        if let folder { enqueue(folder) }
    }

    private func startSpeakerWatch(_ directory: URL) {
        guard presentsWindows, MeetingSpeakerWatch.enabled else { return }
        let watch = MeetingSpeakerWatch(directory: directory, report: { [weak self] summary in
            // 只有次數與停止原因，沒有名字
            Task { @MainActor in self?.record("meeting_speaker_watch", summary) }
        })
        // 與會名單給面板問「也在場嗎？」（只在記憶體）
        watch.onRoster = { [weak self] names, me in
            Task { @MainActor in self?.live.store?.setRoster(names, me: me) }
        }
        speakerWatch = watch
        watch.start()
    }

    /// 對其他 App 動過的輔助使用設定一律在這裡同步關回去；App 要結束時（wait > 0）再多等一下讓紀錄檔寫完。
    private func stopSpeakerWatch(wait: TimeInterval = 0) {
        speakerWatch?.stop(wait: wait)
        speakerWatch = nil
    }

    private func tick() {
        guard let session else { return }
        elapsed = session.elapsed
        micProblem = session.micError
        // 錄音核心自己停下來（寫檔失敗、磁碟快滿）：跟按停止同一個順序——鎖先留著、面板上待送的送完才放，再照一般結束流程收尾。
        if phase == .recording, session.state == .finished || session.state == .stopping {
            phase = .stopping
            timer?.invalidate(); timer = nil
            let drained = live.recordingEnded()
            let s = session
            Task {
                await Self.autoStopped(audioDone: { while s.state == .stopping { try? await Task.sleep(nanoseconds: 100_000_000) } },
                                       pending: drained, releaseLock: { s.releaseLock() }, then: { self.finishStopped(s) })
            }
        }
    }

    func stop() {
        guard phase == .recording, let s = session else { return }
        phase = .stopping
        timer?.invalidate(); timer = nil
        // 面板停止輸入，還沒送出去的動作開始送（最多 2 秒，沒排隊就不等）
        let drained = live.recordingEnded()
        // 結束要明顯：提示音＋浮窗停留約 3 秒（之後的「正在整理」也是 3 秒）。
        playDoubleCue(.stop)
        show("會議錄音結束了，存在本機", seconds: 3)
        Task {
            await Self.wrapUp(stopAudio: { keep in await s.stop(keepLock: keep) }, pending: drained,
                              releaseLock: { s.releaseLock() }, then: { self.finishStopped(s) })
        }
    }

    /// 按停止（以及結束 App）之後的順序：
    /// 1. 聲音立刻停、錄音檔照常收好；
    /// 2. 有面板時鎖先留著，等面板上還沒送出去的動作送完（store.end 本身最多 2 秒；這裡再多一道上限 limit）；
    /// 3. 放掉錄音鎖，才交給會後整理。
    /// 有面板時 pending 一定不是 nil（就算沒有排隊的動作，store.end 也是馬上回來），所以鎖一律在這裡的第 3 步放；
    /// 沒有面板時（不開視窗的情況）pending 是 nil，鎖照舊在 stop 裡就放、完全不等。
    static func wrapUp(stopAudio: (Bool) async -> Void, pending: Task<Void, Never>?, limit: Double = 2.2,
                       releaseLock: () -> Void, then: () -> Void) async {
        let keep = pending != nil
        await stopAudio(keep)
        if let pending {
            await waitAtMost(limit, for: pending)
            releaseLock()
        }
        then()
    }

    /// 錄音核心自己停下來之後的順序：等它把檔案收好（鎖它先留著）→ 面板上待送的送完（最多 limit 秒）→ 放鎖 → 收尾。
    /// 沒有面板時 pending 是 nil，不等；鎖一律在這裡放（核心有沒有留著都一樣，放兩次沒關係）。
    static func autoStopped(audioDone: () async -> Void, pending: Task<Void, Never>?, limit: Double = 2.2,
                            releaseLock: () -> Void, then: () -> Void) async {
        await audioDone()
        if let pending { await waitAtMost(limit, for: pending) }
        releaseLock()
        then()
    }

    /// 等一件事做完，最多 limit 秒。
    static func waitAtMost(_ limit: Double, for pending: Task<Void, Never>) async {
        final class Once { var done = false }
        let once = Once()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let finish: @MainActor () -> Void = { guard !once.done else { return }; once.done = true; c.resume() }
            Task { @MainActor in await pending.value; finish() }
            Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(limit * 1_000_000_000)); finish() }
        }
    }

    /// 結束 App 時等面板最多幾秒（不要讓結束變慢）。
    static let quitDrainLimit: Double = 1

    /// App 要結束時：把錄音好好收尾再走（檔頭寫好、鎖檔拿掉），整理留到下次開啟。
    /// 跟按停止同一個順序：聲音先停、鎖先留著，面板上待送的動作送完（最多 1 秒）才放鎖。
    func stopForQuit() async {
        timer?.invalidate(); timer = nil
        liveScheduler?.cancel()
        stopSpeakerWatch(wait: 1.5)
        if let s = session, phase == .recording || phase == .starting {
            phase = .stopping
            let drained = live.recordingEnded()
            await Self.wrapUp(stopAudio: { keep in await s.stop(keepLock: keep) }, pending: drained, limit: Self.quitDrainLimit,
                              releaseLock: { s.releaseLock() }, then: { self.finishStopped(s, quitting: true) })
        } else if let s = session, phase == .stopping {
            // 停止中（按了停止、或核心自己停下來，正在等面板送完）剛好結束 App：不等原本那條收尾（App 等不到它），
            // 照結束 App 的路做完——等核心把檔收好（最多 1 秒）、放鎖、寫成「已排隊」，下次開啟照常整理。
            // 原本那條之後才跑到收尾也沒關係：finishStopped 只認還在手上的這一場，放鎖兩次也沒事。
            await Self.quitWhileStopping(coreDone: { s.state != .stopping }, limit: Self.quitDrainLimit,
                                         releaseLock: { s.releaseLock() }, then: { self.finishStopped(s, quitting: true) })
        }
    }

    /// 停止中結束 App：核心收好了（最多等 limit 秒）才放鎖；沒收好就不放（核心還在寫檔），交給下次開啟時的恢復流程。
    static func quitWhileStopping(coreDone: () -> Bool, limit: Double, releaseLock: () -> Void, then: () -> Void) async {
        let deadline = Date().addingTimeInterval(limit)
        while !coreDone() && Date() < deadline { try? await Task.sleep(nanoseconds: 50_000_000) }
        if coreDone() { releaseLock() }
        then()
    }

    private func finishStopped(_ s: MeetingRecordingSession, quitting: Bool = false) {
        guard session === s else { return }
        if s.state == .stopping {
            // 核心還在收尾（自己停下來的情況）；等它結束再處理。
            Task { while s.state == .stopping { try? await Task.sleep(nanoseconds: 200_000_000) }; finishStopped(s, quitting: quitting) }
            return
        }
        timer?.invalidate(); timer = nil
        stopSpeakerWatch(wait: quitting ? 1.5 : 0)
        live.recordingEnded()
        let scheduler = liveScheduler
        liveScheduler = nil
        liveConditions?.stop(); liveConditions = nil
        session = nil
        recordingKind = nil
        phase = .idle
        elapsed = s.elapsed
        recordingChanged(false)
        let folder = s.directory
        latestFolder = folder
        let seconds = s.elapsed
        record("meeting_stopped", "\(Int(seconds))s")
        let reason = s.stoppedReason.map { "（\($0)）" } ?? ""
        if seconds < Self.minimumSeconds {
            writeStatus(folder, .tooShort)
            show("會議錄音太短，沒有整理；錄音存在本機\(reason)", seconds: 5)
            if let scheduler { Task { await settleLive(scheduler, thenProcess: nil) } }
            return
        }
        writeStatus(folder, .queued)
        if quitting { scheduler?.cancel(); return }
        announceProcessing(seconds: seconds, reason: reason)
        // 錄音已經收好、狀態已經寫成排隊；會議中辨識的 stop 最多等 2 秒再排去整理
        if let scheduler { Task { await settleLive(scheduler, thenProcess: folder) } } else { enqueue(folder) }
    }

    // MARK: - 結束那一刻講整理要多久、闔上電腦會暫停

    /// 最近整理好的幾場算出的整理速度（最近 8 場的中位數）：跟記錄頁整理中那一頁用同一個 MeetingProgress.ratio。
    func recentProcessingRatio() -> Double? {
        let items = folders().filter { readStatus($0) == .done }.sorted { Self.startedAt($0) > Self.startedAt($1) }
            .prefix(8).map { (folder: $0, seconds: Self.length($0)) }
        return MeetingProgress.ratio(Array(items))
    }

    /// 結束那一刻講的話：估得出來而且至少 2 分鐘就講大約幾分鐘、闔上電腦會暫停；不到 2 分鐘講一兩分鐘；
    /// 還沒有之前的紀錄就用保守的預設速度（MeetingProgress.fallbackRatio）估。錄音長度不合理才說不出時間。
    nonisolated static func processingAnnouncement(meetingSeconds: Double?, ratio: Double?) -> String {
        guard let total = MeetingProgress.estimatedTotal(meetingSeconds: meetingSeconds, ratio: ratio) else { return "正在整理，整理好會跟你說" }
        if total < 120 { return "正在整理，一兩分鐘就好" }
        return "正在整理，大約要 \(MeetingFormat.minutes(total))。闔上電腦會暫停，打開後會接著整理。"
    }

    private func announceProcessing(seconds: TimeInterval, reason: String) {
        let line = Self.processingAnnouncement(meetingSeconds: seconds, ratio: recentProcessingRatio())
        let hold: Double = line.contains("闔上電腦") ? 6 : 4
        guard !reason.isEmpty else { show(line, seconds: hold); return }
        // 自己停下來的（磁碟快滿、寫檔失敗）：先講原因，再講整理要多久
        show("會議錄音結束，存在本機，正在整理\(reason)", seconds: 5)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled, self.phase == .idle, !self.shuttingDown else { return }
            self.show(line, seconds: hold)
        }
    }

    // MARK: - 電腦睡醒：接著整理

    /// 睡醒通知從哪個通知中心來（測試換成自己的）。
    var workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter
    private var wakeObserver: NSObjectProtocol?
    private var lastWakeNotice: Date?
    /// 睡醒後講過幾次「接著整理」（測試與除錯看的）。
    private(set) var wakeNoticeCount = 0
    /// 兩次「接著整理」提示至少隔這麼久（一次睡醒連來幾個通知只講一次）。
    var wakeNoticeGap: TimeInterval = 30
    /// 系統開機以來醒著的秒數（不含睡著的時間）；測試換成假的。
    var awakeSeconds: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// 這一場整理開始時醒著的秒數：睡著的那段不算整理過。
    private var processingStartedAwake: TimeInterval?

    /// 開始看睡醒通知（只掛一次；結束 App 時拿掉）。只做提示，不碰排隊與整理行程。
    func watchWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = workspaceCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteWake() }   // queue 是 .main：已經在主執行緒上
        }
    }

    private func stopWatchingWake() {
        if let wakeObserver { workspaceCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    /// 睡醒了：有會議正在整理或排隊就講一次「接著整理」；沒有就什麼都不做。正在錄音或開始錄音時不打斷錄音條。
    func noteWake(now: Date = Date()) {
        guard !shuttingDown, phase == .idle else { return }
        if let last = lastWakeNotice, now.timeIntervalSince(last) < wakeNoticeGap { return }
        guard let line = wakeLine() else { return }
        lastWakeNotice = now
        wakeNoticeCount += 1
        show(line, seconds: 6)
    }

    /// 「接著整理剛才的會議，大約還要 N 分鐘」：整理中那一場的剩下（睡著的時間不算）加上排隊的每一場。沒有在整理也沒排隊是 nil。
    func wakeLine() -> String? {
        guard processingFolder != nil || !queue.isEmpty else { return nil }
        let ratio = recentProcessingRatio()
        var left = 0.0, known = false
        if let folder = processingFolder, let total = MeetingProgress.estimatedTotal(meetingSeconds: Self.length(folder), ratio: ratio) {
            let awake = processingStartedAwake.map { max(0, awakeSeconds() - $0) } ?? 0
            left += max(0, total - awake); known = true
        }
        for folder in queue {
            if let total = MeetingProgress.estimatedTotal(meetingSeconds: Self.length(folder), ratio: ratio) { left += total; known = true }
        }
        guard known else { return "接著整理剛才的會議" }
        return left < 120 ? "接著整理剛才的會議，一兩分鐘就好" : "接著整理剛才的會議，大約還要 \(MeetingFormat.minutes(left))"
    }

    // MARK: - 會後整理（另一個行程）

    private func enqueue(_ folder: URL) {
        guard !Self.same(processingFolder, folder), !queue.contains(where: { Self.same($0, folder) }) else { return }
        queue.append(folder)
        runNext()
    }

    nonisolated static func same(_ a: URL?, _ b: URL) -> Bool {
        a?.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path
    }

    private func runNext() {
        guard processingFolder == nil, !shuttingDown, !queue.isEmpty else { return }
        // 上一次的整理行程（例如原聲當掉留下的）還拿著該場的鎖：不重跑，過一陣子再看。
        // 等太久（舊行程卡住不結束）就停止重試，留下錯誤與手動重跑的入口。
        let now = Date()
        for folder in queue where Self.processingLockHeld(folder) {
            let since = lockWaitSince[folder.path] ?? now
            lockWaitSince[folder.path] = since
            if now.timeIntervalSince(since) >= lockGiveUp {
                queue.removeAll { Self.same($0, folder) }
                lockWaitSince[folder.path] = nil
                writeStatus(folder, .failed, error: "上一個整理行程一直沒結束（等了 \(Int(lockGiveUp / 60)) 分鐘），這場先不整理；錄音檔都還在")
                record("meeting_process_gave_up", "")
                show("上一個整理行程一直沒結束，這場先不整理（錄音都在）。可以從選單列「重新整理最近一場會議」再試", seconds: 8)
                refreshLatest()
            }
        }
        waitingForOtherProcessor = queue.contains { lockWaitSince[$0.path] != nil && Self.processingLockHeld($0) }
        guard let index = queue.firstIndex(where: { !Self.processingLockHeld($0) }) else {
            if !queue.isEmpty { scheduleRetry() }
            return
        }
        let folder = queue.remove(at: index)
        lockWaitSince[folder.path] = nil
        waitingForOtherProcessor = queue.contains { lockWaitSince[$0.path] != nil }
        processingFolder = folder
        processingStartedAwake = awakeSeconds()
        writeStatus(folder, .running)
        do {
            let process = try launch(folder)
            running = process
            process.terminationHandler = { [weak self] p in
                let code = p.terminationStatus
                Task { @MainActor in self?.processingEnded(folder, code: code) }
            }
        } catch {
            processingFolder = nil
            writeStatus(folder, .failed, error: "整理沒有開始：\(error.localizedDescription)")
            show("會議記錄整理失敗，錄音檔都還在。可以從選單列「在 Finder 顯示」查看", seconds: 6)
            record("meeting_process_failed", "launch")
            runNext()
        }
    }

    /// 該場的整理鎖是不是有別的行程拿著（用 flock 試一下，拿得到就馬上放掉）。
    nonisolated static func processingLockHeld(_ folder: URL) -> Bool {
        let fd = open(folder.appendingPathComponent(processingLockFile).path, O_RDONLY)
        guard fd >= 0 else { return false } // 沒有鎖檔：沒人在整理
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 { flock(fd, LOCK_UN); return false }
        return errno == EWOULDBLOCK
    }

    /// 整理鎖被占著時多久再看一次；測試可以改短。
    var retryDelay: Double = 5
    /// 整理鎖被別的行程占著時，最多等多久就停止重試；測試可以改短。
    var lockGiveUp: TimeInterval = 30 * 60
    private var lockWaitSince: [String: Date] = [:]
    /// 有場次在等別的整理行程放開鎖（選單列照樣顯示「整理中」）。
    @Published private(set) var waitingForOtherProcessor = false
    /// 最近一場整理失敗（選單列給「重新整理最近一場會議」）。
    @Published private(set) var latestFailed = false
    /// 整理好面板沒點就自己收起來的時間；測試可以改短。
    var readyTimeout: Double = 60
    private func scheduleRetry() {
        guard retryTask == nil, !shuttingDown else { return }
        let delay = retryDelay
        retryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.retryTask = nil
            self.runNext()
        }
    }

    private func processingEnded(_ folder: URL, code: Int32) {
        guard Self.same(processingFolder, folder) else { return }
        running = nil
        processingFolder = nil
        processingStartedAwake = nil
        if shuttingDown { writeStatus(folder, .queued); return }
        if code == Self.busyExitCode {
            // 另一個整理行程正拿著這場的鎖：不算失敗，排回去等它結束。
            writeStatus(folder, .queued)
            record("meeting_process_busy", "")
            queue.append(folder)
            scheduleRetry()
            return
        }
        let ready = FileManager.default.fileExists(atPath: folder.appendingPathComponent("會議記錄.md").path)
        if code == 0 && ready {
            writeStatus(folder, .done)
            record("meeting_processed", "ok")
            refreshLatest()
            showReady(folder)
        } else {
            let tail = Self.lastLines(of: folder.appendingPathComponent(Self.logFile), count: 6)
            writeStatus(folder, .failed, error: "整理行程結束碼 \(code)" + (ready ? "" : "，沒有產生會議記錄.md") + (tail.isEmpty ? "" : "\n" + tail))
            record("meeting_process_failed", "exit_\(code)")
            show("會議記錄整理失敗，錄音檔都還在。可以從選單列「在 Finder 顯示」查看", seconds: 6)
            refreshLatest()
        }
        runNext()
    }

    /// 用跟口述引擎同一套方式開：沙盒（不連網）、同一個 venv、同一份資料目錄；再加 nice 與 utility 優先權。
    nonisolated static func processingCommand(root: URL, data: URL, folder: URL,
                                              keepSystemAudio: Bool = !MeetingAudioCleanup.isOn()) -> (executable: URL, arguments: [String], environment: [String: String]) {
        let python = root.appendingPathComponent(".venv/bin/python")
        let arguments = ["-n", "10", "/usr/bin/sandbox-exec", "-f", root.appendingPathComponent("engine/local-only.sb").path,
                         python.path, "-u", root.appendingPathComponent("engine/meeting_process.py").path,
                         folder.path, "--kind", MeetingKind.read(folder).rawValue, "--data-dir", data.path]
            // 設定關掉「電腦聲音幾乎沒聲音時自動清掉」：整理程式不清
            + (keepSystemAudio ? ["--keep-system-audio"] : [])
        var env = ProcessInfo.processInfo.environment
        env["OWNVOICE_DATA_DIR"] = data.path
        env["HF_HUB_OFFLINE"] = "1"; env["TRANSFORMERS_OFFLINE"] = "1"
        env["HF_HUB_DISABLE_TELEMETRY"] = "1"; env["TOKENIZERS_PARALLELISM"] = "false"
        env["PATH"] = "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        // 會議分人工具隨 App 附在 Contents/Helpers；沒有就讓整理行程自己找 repo 建置的那份，再沒有就不分人。
        if let diarizer = bundledDiarizer() { env["OWNVOICE_DIARIZER"] = diarizer.path }
        return (URL(fileURLWithPath: "/usr/bin/nice"), arguments, env)
    }

    nonisolated static func bundledDiarizer(bundle: URL = Bundle.main.bundleURL) -> URL? {
        let url = bundle.appendingPathComponent("Contents/Helpers/fluidaudiocli")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private func launchProcessing(_ folder: URL) throws -> Process {
        guard FileManager.default.isExecutableFile(atPath: root.appendingPathComponent(".venv/bin/python").path) else {
            throw VoiceError.message("本機引擎尚未安裝")
        }
        let command = Self.processingCommand(root: root, data: data, folder: folder)
        let p = Process()
        p.executableURL = command.executable
        p.arguments = command.arguments
        p.environment = command.environment
        p.currentDirectoryURL = root
        p.qualityOfService = .utility
        // 進度與錯誤寫進該場資料夾的 process.log（跟錄音放一起，不進 App 的流程診斷）。
        let log = folder.appendingPathComponent(Self.logFile)
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: log)
        handle.seekToEndOfFile()
        handle.write(Data("\n== \(ISO8601DateFormatter().string(from: Date())) 開始整理 ==\n".utf8))
        p.standardOutput = handle; p.standardError = handle
        p.standardInput = FileHandle.nullDevice
        try p.run()
        try? handle.close() // 子行程已經拿到自己的一份
        return p
    }

    // MARK: - 狀態檔

    func writeStatus(_ folder: URL, _ status: FolderStatus, error: String? = nil) {
        var obj: [String: Any] = ["status": status.rawValue, "at": ISO8601DateFormatter().string(from: Date())]
        if let error { obj["error"] = error }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: folder.appendingPathComponent(Self.statusFile), options: .atomic)
        }
    }

    func readStatus(_ folder: URL) -> FolderStatus? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(Self.statusFile)),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["status"] as? String else { return nil }
        return FolderStatus(rawValue: raw)
    }

    nonisolated static func lastLines(of url: URL, count: Int) -> String {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text.split(separator: "\n").suffix(count).joined(separator: "\n")
    }

    // MARK: - 整理完：右上角的小面板

    /// 整理好了：右上角出一個不搶焦點的小面板（游標留在原處），用滑鼠點貼什麼；60 秒沒點就收起來。
    func showReady(_ folder: URL) {
        readyFolder = folder
        readyLength = Self.length(folder).map { "這場 " + Self.spoken($0) } ?? ""
        pasting = false
        readySuggestion = nil
        readyNamed = false
        readyFailed = false
        readyAccepting = nil
        readyTitleTask?.cancel()
        let ask = readyTitleSuggestion
        readyTitleTask = Task { [weak self] in
            let text = await ask(folder)
            guard let self, !Task.isCancelled, Self.same(self.readyFolder, folder), let text else { return }
            self.readySuggestion = text
            self.growReadyPanel()
        }
        readyTask?.cancel()
        let timeout = readyTimeout
        readyTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) } catch { return }
            guard let self, Self.same(self.readyFolder, folder), !self.pasting else { return }
            self.closeReady()
        }
        guard presentsWindows else { return }
        if readyPanel == nil { readyPanel = MeetingReadyPanel(controller: self) }
        if let screen = NSScreen.main, let panel = readyPanel { placeReadyPanel(panel, visible: screen.visibleFrame) }
        readyPanel?.orderFrontRegardless()
    }

    /// 選單列「貼上最近一場會議記錄…」：叫出同一個面板。
    func showLatestReady() {
        guard let folder = latestReady else { return }
        showReady(folder)
    }

    func closeReady() {
        readyTask?.cancel(); readyTask = nil
        readyTitleTask?.cancel(); readyTitleTask = nil
        readyPanel?.orderOut(nil)
        readyFolder = nil
        readySuggestion = nil
        readyNamed = false
        readyFailed = false
        readyAccepting = nil
    }

    /// 每次叫出面板都整個重設位置與高度（有擬的名字多一列，沒有就是基本高度），上緣固定離螢幕上緣 16；
    /// 不沿用上一次長過的高度，也不會在下面留一塊擋住點擊的透明區。
    func placeReadyPanel(_ panel: NSPanel, visible: NSRect) {
        panel.setFrame(MeetingReadyPanel.frame(visible: visible, hasSuggestion: readySuggestion != nil), display: true)
    }

    /// 擬的名字讀到了：面板多一列，往下長，上緣不動。
    private func growReadyPanel() {
        guard let panel = readyPanel, panel.isVisible else { return }
        var frame = panel.frame
        let height = MeetingReadyPanel.size.height + MeetingReadyPanel.titleRowHeight
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        panel.setFrame(frame, display: true)
    }

    /// 按「用這個名字」：同一顆按鈕，成功了字換成「已命名」（只換字，不拿掉、不停用）。已經命名過就什麼都不做。
    /// 使用者在別處已經自己命名了：不寫（不蓋掉他取的名字），字也是「已命名」。寫失敗：換成「沒寫成功，再點一次」，還能再點。
    /// 引擎還沒回覆的這段時間按鈕上的字不動（不先寫「已命名」，免得沒寫成卻讓人以為寫好了）；這段時間再點同一場不重送。
    func acceptReadyTitle() async {
        guard let folder = readyFolder, let text = readySuggestion, !readyNamed, !Self.same(readyAccepting, folder) else { return }
        readyAccepting = folder
        let result = await setReadyTitle(folder, text)
        if Self.same(readyAccepting, folder) { readyAccepting = nil }
        guard Self.same(readyFolder, folder) else { return }
        readyNamed = result != .failed
        readyFailed = result == .failed
    }

    func revealLatest() {
        guard let folder = latestReady ?? latestFolder else { return }
        reveal(folder)
    }

    func reveal(_ folder: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    /// 點了貼入按鈕：面板先收起來（只會處理這一下），在點的這一刻抓輸入位置。
    /// 有輸入位置就貼；沒有（或口述正在進行、或沒有直接貼成）就放進剪貼簿並說一聲。
    func choose(_ choice: Choice) {
        guard let folder = readyFolder, !pasting else { return }
        pasting = true
        closeReady()
        guard let text = try? String(contentsOf: folder.appendingPathComponent(choice.fileName), encoding: .utf8),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            pasting = false
            show("這場沒有\(choice.fileName)，可以從選單列「在 Finder 顯示」看看", seconds: 5)
            return
        }
        let what = choice.title.replacingOccurrences(of: "貼", with: "")
        guard !dictationBusy(), let target = captureTarget() else {
            copy(text)
            pasting = false
            record("meeting_paste", "\(choice.rawValue)_copied")
            show("已複製到剪貼簿（\(what)）", seconds: 4)
            return
        }
        Task {
            let outcome = await paste(text, target)
            record("meeting_paste", "\(choice.rawValue)_\(outcome)")
            pasting = false
            if outcome == .pasted {
                show("已貼到 \(target.appName)（\(what)）", seconds: 3)
            } else {
                copy(text)
                show("沒有直接貼上，已複製到剪貼簿（\(what)）", seconds: 5)
            }
        }
    }

    /// 面板上的長度：「12 分鐘」「1 小時 5 分鐘」「45 秒」。
    nonisolated static func spoken(_ t: TimeInterval) -> String {
        let s = max(0, Int(t.rounded()))
        if s < 60 { return "\(s) 秒" }
        let m = s / 60
        return m >= 60 ? "\(m / 60) 小時" + (m % 60 == 0 ? "" : " \(m % 60) 分鐘") : "\(m) 分鐘"
    }

    // MARK: - 浮窗

    var indicatorLine: String? {
        switch phase {
        case .starting: return notice ?? "會議錄音開始中…"
        case .recording:
            if let notice { return notice }
            return "會議錄音中　" + Self.clock(elapsed) + (micProblem == nil ? "" : "・麥克風沒在錄")
        case .stopping: return notice ?? "會議錄音結束中…"
        case .idle: return notice
        }
    }

    private func show(_ text: String, seconds: Double) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            guard let self else { return }
            self.notice = nil
            self.updateIndicator()
        }
        updateIndicator()
    }

    private func updateIndicator() {
        guard presentsWindows else { return }
        if indicatorLine == nil { indicator?.orderOut(nil); return }
        if indicator == nil {
            let panel = MeetingIndicatorPanel(contentRect: NSRect(origin: .zero, size: MeetingIndicatorView.size),
                                              styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            // 只是提示：滑鼠點下去穿過它，點到底下的東西，不會被擋住。
            panel.ignoresMouseEvents = true
            panel.contentView = NSHostingView(rootView: MeetingIndicatorView(controller: self, live: live))
            // 滑鼠停一下之後：點一下開關會議面板；按住拖是搬位置（擋到東西就拖開，位置會記住）。
            panel.onClick = { [weak self] in self?.live.indicatorClicked() }
            panel.onDragBegan = { [weak self] in self?.live.dragBegan() }
            panel.onDragMoved = { [weak self, weak panel] origin in
                guard let self, let panel else { return }
                self.moveIndicator(panel, to: origin, mouse: panel.mouseLocation())
            }
            panel.onDragEnded = { [weak self, weak panel] in
                guard let self, let panel else { return }
                self.finishIndicatorDrag(panel)
            }
            // 沒收到「放開」拖動就結束了（切到別的 App、鎖螢幕、錄音結束）：位置照樣記下來
            live.dragLost = { [weak self, weak panel] in
                guard let self, let panel else { return }
                panel.cancelDrag()
                self.finishIndicatorDrag(panel)
            }
            indicator = panel
            placeIndicator(panel)
        } else if let panel = indicator, !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(panel.frame) }) {
            // 原本那個螢幕拔掉了：回到記的位置或預設位置
            placeIndicator(panel)
        }
        indicator?.orderFrontRegardless()
    }

    /// 錄音條出現時放哪：記的位置還在某個螢幕上就用它，不然主螢幕上緣正中。
    private func placeIndicator(_ panel: NSPanel) {
        guard let main = NSScreen.main ?? NSScreen.screens.first else { return }
        let origin = MeetingIndicatorPlacement.restore(saved: MeetingIndicatorPlacement.load(indicatorDefaults),
                                                       size: MeetingIndicatorView.size,
                                                       screens: NSScreen.screens.map(\.visibleFrame), main: main.visibleFrame)
        panel.setFrameOrigin(origin)
    }

    /// 拖的時候：滑鼠在哪個螢幕就夾在那個螢幕的可用範圍裡（可以拖到另一個螢幕）；面板開著就跟著走。
    private func moveIndicator(_ panel: NSPanel, to origin: NSPoint, mouse: NSPoint) {
        let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? panel.screen ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        panel.setFrameOrigin(MeetingIndicatorPlacement.clamp(origin, size: MeetingIndicatorView.size, visible: visible))
        live.indicatorMoved()
    }

    /// 放開：離那個螢幕的預設位置很近就吸回去，不然記下現在的位置。
    /// 吸回去的如果是現在在用的螢幕，就忘掉記的位置（跟沒拖過一樣）；吸在另一個螢幕就照樣記著，下一場還在那個螢幕。
    private func finishIndicatorDrag(_ panel: NSPanel) {
        let size = MeetingIndicatorView.size
        let screen = panel.screen ?? NSScreen.main
        if let visible = screen?.visibleFrame, MeetingIndicatorPlacement.isDefault(panel.frame.origin, size: size, visible: visible) {
            let home = MeetingIndicatorPlacement.defaultOrigin(size: size, visible: visible)
            panel.setFrameOrigin(home)
            MeetingIndicatorPlacement.save(screen == NSScreen.main ? nil : home, indicatorDefaults)
        } else {
            MeetingIndicatorPlacement.save(panel.frame.origin, indicatorDefaults)
        }
        live.dragEnded()
    }

    nonisolated static func clock(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// 選單列的開始／結束那一項：跟會議頁的按鈕同一套說法，後面帶現在的快捷鍵（沒有就不帶）。
    nonisolated static func menuTitle(_ phase: Phase, shortcut: String) -> String {
        let key = shortcut.isEmpty ? "" : "　" + shortcut
        switch phase {
        case .idle: return "開始錄會議" + key
        case .starting: return "會議錄音正在開始…"
        case .recording: return "結束會議錄音" + key
        case .stopping: return "會議錄音正在結束…"
        }
    }

    /// 選單列旁邊的小字：錄音中顯示時間，整理中顯示「整理中」。
    var menuBarText: String? {
        if phase == .starting { return "會議開始中" }
        if phase == .recording { return "會議 " + Self.clock(elapsed) }
        if phase == .stopping { return "會議收尾中" }
        if processingFolder != nil || waitingForOtherProcessor { return "整理中" }
        return nil
    }

    // MARK: - 結束 App

    func shutdown() {
        shuttingDown = true
        stopWatchingWake()
        readyTitleTask?.cancel(); readyTitleTask = nil
        stopSpeakerWatch(wait: 1.5)
        liveScheduler?.cancel(); liveScheduler = nil
        liveConditions?.stop(); liveConditions = nil
        live.shutdown()
        closeReady()
        resumePanel?.orderOut(nil)   // 狀態留著 interrupted，下次開原聲在時限內會再問
        retryTask?.cancel(); retryTask = nil
        timer?.invalidate(); timer = nil
        // 整理到一半：停掉，下次開原聲會接著做（會後處理本身可以續跑）。
        if let p = running, p.isRunning, let folder = processingFolder {
            writeStatus(folder, .queued)
            p.terminate()
        }
    }
}

/// 浮窗：跟口述浮窗同一套膠囊（深綠底、象牙白字、品牌標記），放在畫面上方。
/// 平常滑鼠點擊會穿過去；錄音中滑鼠停在上面一下才點得到，多一句「點一下看會議・可拖動」。
/// 點一下與按住拖由視窗分（MeetingIndicatorPanel），這裡不掛手勢。
struct MeetingIndicatorView: View {
    static let size = NSSize(width: 340, height: 48)
    @ObservedObject var controller: MeetingController
    @ObservedObject var live: MeetingLivePresenter

    /// 錄音條上的提示：面板收著是「點一下看會議」，開著是「點一下收起」；後面帶「可拖動」（擋到東西可以按住拖開）。
    /// 那一行已經很長的時候（麥克風沒在錄）不加「可拖動」，不然更擠；照樣拖得動。
    static func hint(open: Bool, roomy: Bool = true) -> String {
        (open ? "點一下收起" : "點一下看會議") + (roomy ? "・可拖動" : "")
    }

    var body: some View {
        let line = controller.indicatorLine ?? ""
        MeetingIndicatorCapsule(line: line, recording: controller.isRecording,
                                hint: live.hovering && controller.notice == nil
                                    ? Self.hint(open: live.isOpen, roomy: !line.contains("麥克風沒在錄")) : nil)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(line)
            .accessibilityAddTraits(controller.isRecording ? .isButton : [])
            .accessibilityAction { live.indicatorClicked() }
    }
}

/// 錄音條的膠囊本身（出圖也用這個）；hint 有值時右邊多一句淡一點的提示、外框亮一點，表示點得到。
struct MeetingIndicatorCapsule: View {
    let line: String
    let recording: Bool
    var hint: String?
    /// 出圖用：品牌標記停在固定的動態相位。
    var ribbonPhase: Double? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let ivory = Color(red: 0.96, green: 0.95, blue: 0.89)
    private let green = Color(red: 0.07, green: 0.20, blue: 0.17)

    var body: some View {
        HStack(spacing: 10) {
            VoiceRibbon(active: recording, level: 0.3, color: ivory, previewPhase: ribbonPhase).frame(width: 22, height: 18)
            Text(line).font(.system(size: 13, weight: .medium).monospacedDigit()).lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            if let hint {
                Spacer(minLength: 4)
                Text(hint).font(.system(size: 12)).foregroundStyle(ivory.opacity(0.78))
                    .lineLimit(1).fixedSize()
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: hint)
        .foregroundStyle(ivory)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background { Capsule().fill(.ultraThinMaterial); Capsule().fill(green.opacity(0.90)) }
        .overlay(Capsule().strokeBorder(ivory.opacity(hint == nil ? 0.14 : 0.42), lineWidth: 1))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.18), radius: 4, y: 1.5)
        .frame(width: MeetingIndicatorView.size.width, height: MeetingIndicatorView.size.height)
    }
}

/// 整理好面板：跟「貼到其他 App」小視窗同一種不搶焦點的面板（不會變成主視窗、不拿鍵盤焦點），
/// 點按鈕時游標還在原本的 App 裡。沒有任何鍵盤攔截，打字完全不受影響。
final class MeetingReadyPanel: NSPanel {
    static let size = NSSize(width: 360, height: 132)
    /// 擬的名字那一列多出來的高度。
    static let titleRowHeight: CGFloat = 38

    /// 面板在螢幕可用範圍右上角的位置與高度。
    static func frame(visible f: NSRect, hasSuggestion: Bool) -> NSRect {
        let height = size.height + (hasSuggestion ? titleRowHeight : 0)
        return NSRect(x: f.maxX - size.width - 16, y: f.maxY - 16 - height, width: size.width, height: height)
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(controller: MeetingController) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = .floating
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = NSHostingView(rootView: MeetingReadyView(controller: controller))
    }
}

struct MeetingReadyView: View {
    @ObservedObject var controller: MeetingController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VoiceRibbon(active: false, level: 0.35).frame(width: 30, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("會議整理好了").font(.system(size: 15, weight: .semibold))
                    if !controller.readyLength.isEmpty {
                        Text(controller.readyLength).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if let folder = controller.readyFolder {
                    Button("打開記錄") { controller.closeReady(); controller.openRecord(folder) }
                        .buttonStyle(.borderless).controlSize(.regular)
                }
            }
            HStack(spacing: 6) {
                ForEach(MeetingController.Choice.allCases, id: \.rawValue) { choice in
                    Button(choice.title) { controller.choose(choice) }
                        .buttonStyle(.bordered).controlSize(.regular)
                        .disabled(controller.pasting)
                }
                Button("關閉") { controller.closeReady() }
                    .buttonStyle(.borderless).controlSize(.regular)
            }
            // 還沒命名而且擬得出名字：多一列。這裡沒有輸入框（面板不能拿鍵盤焦點，貼回原本的 App 靠它）
            if controller.readySuggestion != nil || controller.readyNamed {
                MeetingReadyTitleRow(controller: controller)
            }
        }
        .padding(16)
        .frame(width: MeetingReadyPanel.size.width,
               height: MeetingReadyPanel.size.height + (controller.readySuggestion != nil ? MeetingReadyPanel.titleRowHeight : 0),
               alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14).fill(.white))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.black.opacity(0.08), lineWidth: 1))
        .tint(accent)
        .preferredColorScheme(.light)
    }
}

/// 整理好面板上「擬的名字＋用這個名字」那一列：按鈕按下去只換字（已命名），不換掉、不停用。
struct MeetingReadyTitleRow: View {
    @ObservedObject var controller: MeetingController

    var body: some View {
        HStack(spacing: 8) {
            Text(controller.readySuggestion ?? "").font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
            Button(controller.readyNamed ? "已命名" : (controller.readyFailed ? "沒寫成功，再點一次" : "用這個名字")) {
                MeetingRecordPage.afterMenuCloses { await controller.acceptReadyTitle() }
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
    }
}

/// 「上一場錄到一半中斷了，要接著錄嗎？」：跟整理好面板同一種不搶焦點的小面板。不回答就一直留著，不會自己開始錄。
final class MeetingResumePanel: NSPanel {
    static let size = NSSize(width: 360, height: 132)
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(controller: MeetingController) {
        super.init(contentRect: NSRect(origin: .zero, size: Self.size),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        level = .floating
        isOpaque = false; backgroundColor = .clear; hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = NSHostingView(rootView: MeetingResumeView(controller: controller))
    }
}

private struct MeetingResumeView: View {
    @ObservedObject var controller: MeetingController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VoiceRibbon(active: false, level: 0.35).frame(width: 30, height: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text("上一場會議錄到一半中斷了").font(.system(size: 15, weight: .semibold))
                    Text(controller.resumeOfferLength + "，可以接著錄成同一場").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            HStack(spacing: 6) {
                Button("接著錄") { controller.acceptResume() }
                    .buttonStyle(.borderedProminent).controlSize(.regular)
                Button("不用，直接整理") { controller.declineResume() }
                    .buttonStyle(.bordered).controlSize(.regular)
            }
        }
        .padding(16)
        .frame(width: MeetingResumePanel.size.width, height: MeetingResumePanel.size.height, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14).fill(.white))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.black.opacity(0.08), lineWidth: 1))
        .tint(accent)
        .preferredColorScheme(.light)
    }
}
