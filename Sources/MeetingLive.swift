import Foundation

// 會議中辨識的排程：錄音中由畫面這一側決定什麼時候叫引擎做一步（docs/MEETING.md「會議中辨識」）。
// 口述永遠優先：口述按鍵一按下去就不再送新的 step；口述結果回來隔 1 秒才恢復。同一時間只有一件在路上，
// 每件回來後等 max(1.5 × 這次花的時間, next_in_s) 再送下一件。錄音收尾不能被 stop 延後：stop 最多等 2 秒。
// 總開關預設關；關著時這裡一個指令都不送、什麼都不啟動。
// 逾時只有一套：排程這一側 start／step 8 秒就放棄、關掉這一場；引擎那一側（EngineClient）會議指令 10 秒還沒回就整個停掉重開。
// 引擎一次只做一件，按口述時如果前面卡著一件會議指令，口述的指令排在它後面；引擎被這個逾時停掉時，排著的口述照主線
// 「引擎當掉」的處理走：說話中的 stream_step 失敗 → 說完改走整段辨識（transcribe，會自己把引擎再開起來）；
// 說完時的 stream_finish 失敗 → 同樣自己退回整段辨識再跑一次；直接排著的 transcribe 失敗 → 這次口述顯示失敗、原始錄音留在紀錄，
// 使用者可以按重新辨識。這裡不另外加口述的分支。

// MARK: - 總開關

enum MeetingLiveSwitch {
    /// 偏好設定的鍵（`defaults write ai.nelsen.ownvoice meetingLiveEnabled -bool YES` 也能開）。
    static let key = "meetingLiveEnabled"
    /// 實體記憶體不到 16 GB 的機器：預設關，設定頁講原因。容許系統回報的數字略少一點。
    static func smallMemory(_ physical: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physical < 16 * 1_073_741_824 - 512 * 1_048_576
    }
    /// 預設一律關（這一版還在驗）；有存過就照存的。
    static func isOn(_ defaults: UserDefaults) -> Bool { defaults.object(forKey: key) as? Bool ?? false }

    static let settingsTitle = "開會時邊錄邊轉成文字"
    static func settingsNote(smallMemory: Bool) -> String {
        smallMemory
            ? "這台電腦記憶體不到 16 GB，預設關著：開著時轉文字用的模型會一直留在記憶體裡（大約多占 1.5 GB），可能讓口述與其他 App 變慢。關著時會議照樣錄、結束後照樣整理，只是開會當下看不到逐字。"
            : "開著時，會議面板的「剛剛講到」會跟著出現最近幾句逐字。口述永遠優先：你一按口述就先讓開。電腦太忙、太熱或開了低耗電模式會自己暫停；結束後的整理不受影響。"
    }
    /// 面板上那行小字：這一場沒有開會議中辨識。
    static func panelNote(smallMemory: Bool) -> String {
        smallMemory ? "這台電腦記憶體較小，開會時不邊錄邊轉文字；結束後一樣會整理"
                    : "邊錄邊轉文字沒有開（設定裡可以打開）；結束後一樣會整理"
    }

    /// 引擎只在啟動那一刻讀總開關。開關打開了、引擎正在跑卻沒帶到：只在會議結束後、下一場會議開始前（還沒送任何會議指令）
    /// 檢查，口述閒著才重開一次讓它生效（下一個指令會自己再啟動引擎）。口述剛閒下來那一刻不重開。
    static func shouldRelaunchEngine(enabled: Bool, engineRunning: Bool, engineHasSwitch: Bool,
                                     dictationIdle: Bool, meetingRecording: Bool) -> Bool {
        enabled && engineRunning && !engineHasSwitch && dictationIdle && !meetingRecording
    }

    /// 給排程看的「口述閒了幾秒」；nil＝口述忙（正在錄、正在等結果，或口述鍵按著）。
    /// 口述鍵的旗標是真、但口述其實一直閒著超過 staleAfter 秒：fn 放開的事件漏掉了，當作已經放開（clearKey＝true，
    /// 只清排程這邊的旗標；口述自己的判斷不動）。
    static func dictationIdle(busy: Bool, keyHeld: Bool, keyHeldSince: TimeInterval, idleSince: TimeInterval,
                              now: TimeInterval, staleAfter: TimeInterval = 5) -> (idle: TimeInterval?, clearKey: Bool) {
        if busy { return (nil, false) }
        if keyHeld {
            let quiet = now - max(keyHeldSince, idleSince)
            return quiet > staleAfter ? (quiet, true) : (nil, false)
        }
        return (now - idleSince, false)
    }
}

// MARK: - 指令送給誰

/// 會議中辨識的三個指令送去哪裡。預設是口述引擎（EngineClient.call）；之後要換成獨立行程只換這一層。
@MainActor
protocol MeetingLiveTransport: AnyObject {
    func start(folder: URL) async throws -> [String: Any]
    func step(folder: URL, since: Int?) async throws -> [String: Any]
    func stop(folder: URL) async throws -> [String: Any]
}

@MainActor
final class EngineLiveTransport: MeetingLiveTransport {
    let call: (String, [String: Any]) async throws -> [String: Any]
    init(call: @escaping (String, [String: Any]) async throws -> [String: Any]) { self.call = call }

    func start(folder: URL) async throws -> [String: Any] { try await call("meeting_live_start", ["folder": folder.path]) }
    func step(folder: URL, since: Int?) async throws -> [String: Any] {
        var args: [String: Any] = ["folder": folder.path]
        if let since { args["since"] = since }
        return try await call("meeting_live_step", args)
    }
    func stop(folder: URL) async throws -> [String: Any] { try await call("meeting_live_stop", ["folder": folder.path]) }
}

// MARK: - 暫停的條件（記憶體吃緊、過熱、低耗電）

enum MeetingLivePause: String, Equatable {
    case memory, thermal, lowPower
    var note: String {
        switch self {
        case .memory: return "記憶體吃緊，先只錄音；結束後一樣會整理"
        case .thermal: return "電腦有點熱，邊錄邊轉文字先暫停；結束後一樣會整理"
        case .lowPower: return "低耗電模式開著，邊錄邊轉文字先暫停；結束後一樣會整理"
        }
    }
}

/// 只在排程跑著的時候才聽：系統記憶體壓力（不用權限）、過熱、低耗電模式。
final class MeetingLiveConditions: @unchecked Sendable {
    private let lock = NSLock()
    private var level: DispatchSource.MemoryPressureEvent = .normal
    private var source: DispatchSourceMemoryPressure?

    func start() {
        let s = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global(qos: .utility))
        s.setEventHandler { [weak self, weak s] in
            guard let self, let s else { return }
            self.lock.lock(); self.level = s.data; self.lock.unlock()
        }
        s.resume()
        source = s
    }

    func stop() { source?.cancel(); source = nil }

    var current: MeetingLivePause? {
        lock.lock(); let critical = level.contains(.critical); lock.unlock()
        if critical { return .memory }
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical { return .thermal }
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return .lowPower }
        return nil
    }
}

// MARK: - 給面板的東西

/// 一筆定案的逐字（meeting_live_step 的 new.transcript）。
struct LiveTranscriptRow: Equatable {
    var seq: Int
    var stem: String
    var start: Double
    var end: Double
    var wall: String      // 「14:31:05」
    var status: String    // recognized／silent／failed／skipped
    var text: String
}

/// 排程器交給面板的一包：新的逐字、即時那一句、模式與小字。
struct MeetingLiveFeed: Equatable {
    var transcript: [LiveTranscriptRow] = []
    /// nil：這次沒提；.some(nil)：即時那一句清掉。
    var now: LiveNow?? = nil
    var mode: LiveMode? = nil
    var note: String?? = nil
}

extension LiveJSON {
    static func row(_ d: [String: Any]) -> LiveTranscriptRow? {
        guard let seq = (d["seq"] as? NSNumber)?.intValue else { return nil }
        return LiveTranscriptRow(seq: seq, stem: (d["stem"] as? String) ?? "",
                                 start: (d["start"] as? NSNumber)?.doubleValue ?? 0, end: (d["end"] as? NSNumber)?.doubleValue ?? 0,
                                 wall: (d["wall"] as? String) ?? "", status: (d["status"] as? String) ?? "recognized",
                                 text: (d["text"] as? String) ?? "")
    }

    /// meeting_live_step 的回傳 → 給面板的一包。new.lines、new.people 這一版固定是空的，不讀。
    static func feed(_ json: [String: Any]) -> MeetingLiveFeed {
        var f = MeetingLiveFeed()
        if let mode = (json["mode"] as? String).flatMap(LiveMode.init(rawValue:)) { f.mode = mode }
        if json.keys.contains("note") { f.note = .some(json["note"] as? String) }
        if let new = json["new"] as? [String: Any] {
            f.transcript = list(new["transcript"], row)
            if new.keys.contains("now") { f.now = .some(now(new["now"])) }
        }
        return f
    }
}

// MARK: - 排程

@MainActor
final class MeetingLiveScheduler {
    struct Timing {
        var stepTimeout: TimeInterval = 8
        var startTimeout: TimeInterval = 8
        var stopWait: TimeInterval = 2
        /// 口述結果回來後至少隔這麼久才送。
        var afterDictation: TimeInterval = 1
        /// 等的時候多久看一次口述有沒有開始（按下去就不送）。
        var poll: TimeInterval = 0.25
        /// 暫停超過這麼久，引擎那邊已經自己收掉這一場，恢復時先重新 start。
        var engineIdle: TimeInterval = 90
        /// 引擎沒回應（停了、重開中）：隔多久再試、最多連續幾次。
        var retryAfterError: TimeInterval = 3
        var maxErrors = 3
        /// 引擎一直回「還沒開始」：連續重開幾次還是不行就停這一場。
        var maxRestarts = 3
        /// 一場裡進入「落後」幾次就自己停（計畫第 6 題）。
        var maxBehind = 3
        /// 沒給 next_in_s 時等多久。
        var defaultNext: TimeInterval = 1
    }

    enum State: Equatable {
        case idle, running
        /// 這一場不做了（原因寫進面板那行小字；錄音照常）。
        case off(String)
        case ended
    }

    let folder: URL
    let transport: MeetingLiveTransport
    var timing = Timing()
    /// 口述閒了幾秒；nil＝口述正在錄、正在等結果，或按鍵按著。
    var dictationIdleFor: () -> TimeInterval? = { .infinity }
    var pause: () -> MeetingLivePause? = { nil }
    /// 總開關（錄音中被關掉就停）。
    var enabled: () -> Bool = { true }
    var deliver: (MeetingLiveFeed) -> Void = { _ in }
    /// 流程診斷：只記事件與原因代碼，不記逐字與名字。
    var record: (String, String) -> Void = { _, _ in }
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var sleep: (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    private(set) var state: State = .idle
    private(set) var cursor = 0
    /// 正在路上的那一件（測試看「同時只有一件」）。
    private(set) var inFlight = 0
    private(set) var maxInFlight = 0
    private(set) var behindCount = 0
    private var loop: Task<Void, Never>?
    private var needsStart = true
    private var lastMode: LiveMode = .normal
    private var errors = 0
    /// 連續重開了幾次（中間只要有一次正常的 step 就歸零）。
    private var restarts = 0

    init(folder: URL, transport: MeetingLiveTransport) {
        self.folder = folder
        self.transport = transport
    }

    /// 錄音開始（含「接著錄」）時呼叫：先 start，之後照節奏 step。
    func begin() {
        guard loop == nil else { return }
        state = .running
        needsStart = true
        loop = Task { [weak self] in await self?.run() }
    }

    /// 錄音停下：不再送 step，送 stop 最多等 timing.stopWait 秒（卡住也照樣往下走）。
    func end() async {
        loop?.cancel(); loop = nil
        let wasStarted = started
        started = false
        if case .off = state { state = .ended; return }
        state = .ended
        guard wasStarted else { return }
        let folder = folder
        let r = await timed(timing.stopWait) { [transport] in try await transport.stop(folder: folder) }
        if case .timedOut = r { record("meeting_live_stop", "timeout") }
    }

    /// App 要結束：不等。
    func cancel() { loop?.cancel(); loop = nil; state = .ended }

    private var started = false

    // MARK: 迴圈

    private func run() async {
        var waitUntil: TimeInterval = 0
        var pausedSince: TimeInterval?
        var pausedFor: MeetingLivePause?
        while !Task.isCancelled, state == .running {
            if !enabled() {
                stopSession("switch_off", note: nil)
                return
            }
            if let p = pause() {
                if pausedFor != p {
                    pausedFor = p
                    pausedSince = pausedSince ?? now()
                    record("meeting_live_pause", p.rawValue)
                    deliver(MeetingLiveFeed(mode: .paused, note: .some(p.note)))
                }
                await sleep(1)
                continue
            }
            if let since = pausedSince {
                if now() - since >= timing.engineIdle { needsStart = true }
                pausedSince = nil; pausedFor = nil
                record("meeting_live_resume", "")
                deliver(MeetingLiveFeed(mode: lastMode, note: .some(nil)))
            }
            // 口述優先：按鍵按著、錄著、等結果，或剛回來不到 1 秒，都不送
            guard let idle = dictationIdleFor(), idle >= timing.afterDictation else {
                await sleep(timing.poll); continue
            }
            if needsStart {
                guard await sendStart() else { continue }
                continue
            }
            let left = waitUntil - now()
            if left > 0 { await sleep(min(timing.poll, left)); continue }
            // 先等這一件回來，再從「回來的那一刻」起算（寫成 now() + await … 會先取送出前的時間）
            let wait = await sendStep()
            waitUntil = now() + wait
        }
    }

    /// 回傳 true：可以接著 step。
    private func sendStart() async -> Bool {
        let folder = folder
        started = true   // 送出去就算：之後一定補一個 stop
        let r = await timed(timing.startTimeout) { [transport] in try await transport.start(folder: folder) }
        // 等的時候錄音已經停了（end／cancel）：結果不理
        guard !Task.isCancelled, state == .running else { return false }
        switch r {
        case .timedOut:
            stopSession("start_timeout", note: Self.stoppedNote)
            return false
        case .failed:
            return await engineTrouble("start_error")
        case .value(let json):
            // 錯誤次數只在 step 成功時歸零：start 會過、step 一直失敗的引擎也會在第三次停下
            if json["enabled"] as? Bool == true, json["disabled"] as? Bool != true {
                needsStart = false
                record("meeting_live_started", "")
                return true
            }
            let reason = (json["reason"] as? String) ?? "error"
            stopSession("start_" + reason, note: Self.startNote(reason, json))
            return false
        }
    }

    /// 回傳下一次要等幾秒。
    private func sendStep() async -> TimeInterval {
        let folder = folder, since = cursor
        let t0 = now()
        let r = await timed(timing.stepTimeout) { [transport] in try await transport.step(folder: folder, since: since) }
        let cost = now() - t0
        guard !Task.isCancelled, state == .running else { return 0 }
        switch r {
        case .timedOut:
            // 不重試到把口述卡住：這一場就停
            stopSession("step_timeout", note: Self.stoppedNote)
            return 0
        case .failed:
            _ = await engineTrouble("step_error")
            return 0
        case .value(let json):
            errors = 0
            let suggested = (json["next_in_s"] as? NSNumber)?.doubleValue
            if json["yielded"] as? String == "dictation" {
                return max(1.5 * cost, suggested ?? timing.defaultNext)
            }
            if let reason = json["reason"] as? String, reason == "not_started" || reason == "timed_out" {
                // 引擎重開過、或這一場被引擎收掉：重新 start 再接著做（cursor 照舊）。
                // 重開了 maxRestarts 次還是「還沒開始」：不再一直重開，這一場就停（錄音照常）
                restarts += 1
                record("meeting_live_restart", "\(reason) \(restarts)")
                if restarts > timing.maxRestarts {
                    stopSession("restart_loop", note: Self.restartLoopNote)
                    return 0
                }
                needsStart = true
                return 0
            }
            restarts = 0
            if json["disabled"] as? Bool == true || json["mode"] as? String == "off" {
                let code = ((json["error"] as? [String: Any])?["code"] as? String) ?? "off"
                // 引擎停下時的 note 一律換成畫面這邊的同一句：NOTE_STOPPED 現在跟它一字不差；
                // NOTE_NOT_STARTED（「要重新開始」是給程式看的）不直接給使用者看。錄音中的其他 note（跟不上、讀不到）照引擎原句。
                stopSession("engine_" + code, note: Self.stoppedNote, feed: LiveJSON.feed(json))
                return 0
            }
            var feed = LiveJSON.feed(json)
            if let c = (json["cursor"] as? NSNumber)?.intValue { cursor = max(cursor, c) }
            if let mode = feed.mode {
                if mode == .behind && lastMode != .behind {
                    behindCount += 1
                    record("meeting_live_behind", "\(behindCount)")
                }
                lastMode = mode
            }
            if behindCount >= timing.maxBehind {
                feed.mode = nil; feed.note = nil
                deliver(feed)
                stopSession("behind_\(behindCount)", note: Self.behindTooOftenNote)
                return 0
            }
            deliver(feed)
            // 一次最多回 200 筆：滿了就馬上接著拿
            if feed.transcript.count >= 200 { return 0 }
            return max(1.5 * cost, suggested ?? timing.defaultNext)
        }
    }

    private func engineTrouble(_ event: String) async -> Bool {
        errors += 1
        record("meeting_live_" + event, "\(errors)")
        if errors >= timing.maxErrors {
            stopSession(event, note: Self.stoppedNote)
            return false
        }
        needsStart = true
        await sleep(timing.retryAfterError)
        return false
    }

    private func stopSession(_ reason: String, note: String?, feed: MeetingLiveFeed? = nil) {
        record("meeting_live_off", reason)
        var f = feed ?? MeetingLiveFeed()
        f.mode = .off
        f.note = .some(note ?? MeetingLiveSwitch.panelNote(smallMemory: false))
        f.now = .some(nil)
        deliver(f)
        state = .off(reason)
        loop = nil
        // 已經 start 過的要告訴引擎收掉（不等）
        if started {
            let folder = folder
            Task { [transport] in _ = try? await transport.stop(folder: folder) }
            started = false
        }
    }

    // MARK: 文案

    static let stoppedNote = "邊錄邊轉文字停了；錄音照常，結束後一樣會整理"
    static let restartLoopNote = "邊錄邊轉文字一直接不上這一場，先停；錄音照常，結束後一樣會整理"
    static let behindTooOftenNote = "這場電腦一直跟不上，邊錄邊轉文字先停；錄音照常，結束後一樣會整理"

    static func startNote(_ reason: String, _ json: [String: Any]) -> String {
        switch reason {
        case "off": return "開關剛打開，這一場還沒有邊錄邊轉文字（下一場會自己生效）；結束後一樣會整理"
        case "model_missing": return "轉文字用的模型還沒下載好，這一場先只錄音；結束後一樣會整理"
        case "version": return "原聲剛更新過，這一場先只錄音（重新開啟原聲就好）；結束後一樣會整理"
        case "folder_missing", "folder":
            let message = ((json["error"] as? [String: Any])?["message"] as? String) ?? "找不到這一場的資料夾"
            return "邊錄邊轉文字沒有開始：\(message)"
        default: return stoppedNote
        }
    }

    // MARK: 有上限的等待

    enum Timed<T> { case value(T), failed(Error), timedOut }

    private final class Box<T> { var result: Timed<T>? }

    /// 等一件事做完，最多 limit 秒；時間到就不等了（那件事自己做完也不理它）。
    func timed<T>(_ limit: TimeInterval, _ op: @escaping @MainActor () async throws -> T) async -> Timed<T> {
        let box = Box<T>()
        inFlight += 1; maxInFlight = max(maxInFlight, inFlight)
        Task { @MainActor [weak self] in
            do { box.result = .value(try await op()) } catch { box.result = .failed(error) }
            self?.inFlight -= 1
        }
        let t0 = now()
        while box.result == nil {
            if Task.isCancelled { return .timedOut }
            let left = limit - (now() - t0)
            if left <= 0 { return .timedOut }
            await sleep(min(0.05, left))
        }
        return box.result!
    }
}
