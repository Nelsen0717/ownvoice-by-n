import AppKit
import Foundation
import IOKit.pwr_mgt

/// 一場會議錄音：麥克風一條、電腦聲音一條，各寫各的檔，外加 session.json。
/// 這個類別不管畫面；測試 App 與原聲本體都用它。
/// 麥克風在 macOS 14 都能錄；電腦聲音要 macOS 14.4（process tap），較舊的系統只錄麥克風。
@MainActor
final class MeetingRecordingSession {
    enum TrackKind: String { case mic, system }
    enum State: String { case idle, starting, recording, stopping, finished }

    struct TrackStatus {
        var line: String
        var levelDBFS: Double
        var hasSound: Bool
    }

    /// 開始時才真正占下（同一秒開兩場會自動加 -2、-3，不寫進別場）。
    private(set) var directory: URL
    private(set) var state: State = .idle
    private(set) var startedAt: Date?
    private(set) var endedAt: Date?
    private(set) var micError: String?
    private(set) var systemError: String?
    private(set) var events: [[String: Any]] = []
    private(set) var errors: [String] = []
    private(set) var echo: MeetingEchoEstimate.Result?
    /// 畫面上「這場是什麼」，可不填。
    var title = ""
    /// 這一場是「會議」（meeting）還是「一個人講」（talk）；寫進 session.json，整理時照它（一個人講不列要做的事）。
    /// 接著錄時沿用第一段的（mergeResumed 會蓋回原本的）。
    var kind = "meeting"
    /// 因為寫檔失敗或磁碟快滿而自動停止時的白話原因。
    private(set) var stoppedReason: String?
    /// 錄音中放在上一層資料夾的鎖檔；別的背景工作看到它就不搶晶片。
    let lockURL: URL
    static let minimumFreeBytes: Int64 = 300_000_000

    private var micTrack: MeetingTrack?
    private var systemTrack: MeetingTrack?
    private let mic = MicrophoneCapture()
    private var system: SystemAudioCapture?
    private let watcher = DefaultDeviceWatcher()
    private var workspaceObservers: [NSObjectProtocol] = []
    private var metadataTimer: Timer?
    private var watchdogTimer: Timer?
    private var lastWatchdogRestart = Date.distantPast
    private var restartPending = false
    private var systemStarting = false
    private var systemRestarts = 0
    private var systemRateMismatches = 0
    private var systemRateRejected = 0
    /// 除錯開關打開時才有：電腦聲音每一條緩衝區各自存檔（見 SystemBufferDump）。
    private var bufferDump: SystemBufferDump?
    private var startHost: UInt64 = 0
    private var micStartedAt: Date?
    private var systemStartedAt: Date?
    private var sleepAssertion: IOPMAssertionID = 0

    /// 當掉後接著錄的第幾段（0 是第一次）；接著錄時檔名是 mic.1.wav、system.1.wav…
    private(set) var part = 0
    /// 接著錄：資料夾已經有前幾段，session.json 裡原本的開始時間、標題、事件都要留著。
    private let resuming: Bool
    private var previous: [String: Any] = [:]
    /// 前幾段已經錄了多久（看檔案實際長度），畫面上的計時與「太短不整理」都接著算。
    private(set) var priorSeconds: TimeInterval = 0

    /// lockURL 不給就放在 baseDirectory 底下的 recording.lock（測試 App 的位置）。
    init(baseDirectory: URL, lockURL: URL? = nil) {
        resuming = false
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        // 真正的資料夾在 start() 用 claimFolder 占下；同一秒第二場會變成 -2、-3…，不碰已有的錄音。
        directory = baseDirectory.appendingPathComponent(stamp.string(from: Date()), isDirectory: true)
        self.lockURL = lockURL ?? baseDirectory.appendingPathComponent("recording.lock")
    }

    /// 接著錄同一場（原聲當掉或被強制結束後，使用者按了「接著錄」）：同一個資料夾、下一段的檔名。
    init(resuming folder: URL, lockURL: URL) {
        resuming = true
        directory = folder
        self.lockURL = lockURL
    }

    /// 下一段的編號：資料夾裡已有 mic.wav、mic.1.wav… 就是最大的那個加一。
    nonisolated static func nextPart(in folder: URL) -> Int {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var used = -1
        for name in names {
            for track in ["mic", "system"] where name.hasPrefix(track) && (name.hasSuffix(".wav") || name.hasSuffix(".timeline.jsonl")) {
                let rest = name.dropFirst(track.count)
                if rest.hasPrefix(".wav") || rest.hasPrefix(".timeline") { used = max(used, 0) }
                else if rest.hasPrefix("."), let n = Int(rest.dropFirst().prefix { $0.isNumber }) { used = max(used, n) }
            }
        }
        return used + 1
    }

    /// 已經錄了多久：每一條把各段的實際長度加起來，取最長的那條。
    nonisolated static func recordedSeconds(in folder: URL) -> TimeInterval {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        var perTrack: [String: Double] = [:]
        for name in names where name.hasSuffix(".wav") && !name.hasPrefix(".") {
            guard let info = try? MeetingWAVFile.info(folder.appendingPathComponent(name)) else { continue }
            let track = String(name.prefix { $0 != "." })
            perTrack[track, default: 0] += Double(info.actualFrames) / Double(max(1, info.sampleRate))
        }
        return perTrack.values.max() ?? 0
    }

    /// 用 mkdir（不帶中間層）占下資料夾：已存在就換 -2、-3…，兩場同一秒開始也各自一個資料夾。
    nonisolated static func claimFolder(_ wanted: URL) throws -> URL {
        let parent = wanted.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let base = wanted.lastPathComponent
        for n in 1...999 {
            let candidate = n == 1 ? wanted : parent.appendingPathComponent("\(base)-\(n)", isDirectory: true)
            if mkdir(candidate.path, 0o755) == 0 { return candidate }
            if errno != EEXIST { throw MeetingAudioError.file("無法建立資料夾 \(candidate.lastPathComponent)（\(String(cString: strerror(errno)))）") }
        }
        throw MeetingAudioError.file("同一秒已經有太多場錄音")
    }

    static func freeBytes(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let v = values?.volumeAvailableCapacityForImportantUsage, v > 0 { return v }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// 錄音時不讓系統因為閒置睡著（螢幕可以暗）。蓋上螢幕仍會睡，這擋不了。
    private func preventIdleSleep(_ on: Bool) {
        if on, sleepAssertion == 0 {
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn), "原聲會議錄音進行中" as CFString, &sleepAssertion)
            log(r == kIOReturnSuccess ? "idle_sleep_prevented" : "idle_sleep_prevent_failed", ["code": Int(r)])
        } else if !on, sleepAssertion != 0 {
            IOPMAssertionRelease(sleepAssertion)
            sleepAssertion = 0
        }
    }

    private func writeLock() {
        let info: [String: Any] = ["pid": Int(getpid()), "directory": directory.path, "started_at": ISO8601DateFormatter().string(from: Date())]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.sortedKeys]) { try? data.write(to: lockURL, options: .atomic) }
    }

    var elapsed: TimeInterval {
        guard let startedAt else { return priorSeconds }
        return priorSeconds + (endedAt ?? Date()).timeIntervalSince(startedAt)
    }

    // MARK: - 開始／停止

    func start() async {
        guard state == .idle else { return }
        state = .starting
        do {
            // 不用 withIntermediateDirectories 建本身：資料夾若在這之間被別人建了就失敗，不寫進別場。
            if resuming {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDir), isDir.boolValue else {
                    throw MeetingAudioError.file("上一場的資料夾不見了")
                }
                if let data = try? Data(contentsOf: directory.appendingPathComponent("session.json")),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { previous = obj }
                title = previous["title"] as? String ?? ""
                part = Self.nextPart(in: directory)
                priorSeconds = Self.recordedSeconds(in: directory)
            } else {
                directory = try Self.claimFolder(directory)
            }
            if let free = Self.freeBytes(at: directory), free < Self.minimumFreeBytes {
                throw MeetingAudioError.file("磁碟剩不到 \(free / 1_000_000) MB，先清出空間再錄")
            }
            // 檔案一律 O_EXCL 建立：接著錄也絕不覆蓋前幾段。
            micTrack = try MeetingTrack(name: "mic", directory: directory, part: part)
            systemTrack = try MeetingTrack(name: "system", directory: directory, part: part)
        } catch {
            errors.append("無法開始：\(error)")
            stoppedReason = "無法開始：\(error)"
            state = .finished
            return
        }
        startedAt = Date()
        startHost = HostClock.now()
        writeLock()
        preventIdleSleep(true)
        log(resuming ? "session_resumed" : "session_start", ["part": part, "prior_seconds": (priorSeconds * 10).rounded() / 10,
                              "output": SystemAudioCapture.describe(SystemAudioCapture.defaultOutputDevice()),
                              "input": SystemAudioCapture.describe(SystemAudioCapture.defaultInputDevice())])
        noteBluetoothInput()
        writeMetadata()

        // 先麥克風（第一個允許視窗），再電腦聲音（第二個允許視窗）。
        let micAllowed = await MicrophoneCapture.requestPermission()
        // 等權限視窗的時候可能已經被停止了：停止那邊已經收好檔案、鎖檔與防睡眠，這裡什麼都不要再開。
        guard state == .starting else { return }
        if micAllowed {
            mic.onChunk = { [weak track = micTrack] in track?.ingest($0) }
            mic.onReconfigured = { [weak self] format, error in
                Task { @MainActor in
                    guard let self else { return }
                    if let error { self.micError = "\(error)"; self.errors.append("麥克風重開失敗：\(error)") }
                    else { self.micError = nil }
                    self.log("mic_reconfigured", ["format": format, "input": SystemAudioCapture.describe(SystemAudioCapture.defaultInputDevice()), "ok": error == nil])
                    self.micTrack?.mark("mic_reconfigured", detail: ["format": format])
                }
            }
            do { try mic.start(); micStartedAt = Date(); log("mic_started", ["format": mic.formatDescription]) }
            catch { micError = "\(error)"; errors.append("麥克風：\(error)") }
        } else {
            micError = "沒有麥克風權限"
            errors.append("麥克風：沒有權限（系統設定 → 隱私權與安全性 → 麥克風）")
        }

        // 電腦聲音在背景建立：權限視窗沒按、被拒、建不起來，都不擋住麥克風與畫面。
        Task { @MainActor in await self.startSystem(reason: "start") }

        watcher.start(output: { [weak self] in
            Task { @MainActor in self?.outputDeviceChanged() }
        }, input: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.log("input_device_changed", ["input": SystemAudioCapture.describe(SystemAudioCapture.defaultInputDevice())])
                self.noteBluetoothInput()
            }
        })
        let ws = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.log("system_will_sleep", [:]); self?.micTrack?.mark("sleep"); self?.systemTrack?.mark("sleep"); self?.writeMetadata() }
        })
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.didWake() }
        })
        workspaceObservers.append(ws.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.log("screens_did_sleep", [:]) }
        })
        metadataTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.writeMetadata() }
        }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.watchdog() }
        }
        state = .recording
    }

    /// 有些裝置切換不會送通知，資料就默默停了。超過 3 秒沒收到就重建（最多每 10 秒一次）。
    /// tap 在沒聲音時仍會持續送「靜音」進來，所以「沒收到資料」代表真的斷了，不是安靜。
    private func watchdog() {
        guard state == .recording else { return }
        let now = Date()
        if system != nil, let last = systemTrack?.liveState.lastChunkAt, now.timeIntervalSince(last) > 3,
           now.timeIntervalSince(lastWatchdogRestart) > 10 {
            lastWatchdogRestart = now
            log("system_stalled", ["seconds_without_data": Int(now.timeIntervalSince(last))])
            scheduleSystemRestart("電腦聲音停止送資料")
        }
        if let last = micTrack?.liveState.lastChunkAt, now.timeIntervalSince(last) > 3 { mic.ensureRunning() }
        // 寫檔失敗或磁碟快滿：停下來保住已寫的部分，不默默繼續。
        if let failure = micTrack?.fatalError ?? systemTrack?.fatalError {
            stoppedReason = "寫檔失敗，已自動停止並保住已錄的部分（\(failure)）"
        } else if let free = Self.freeBytes(at: directory), free < Self.minimumFreeBytes / 2 {
            stoppedReason = "磁碟只剩 \(free / 1_000_000) MB，已自動停止並保住已錄的部分"
        }
        if let reason = stoppedReason {
            errors.append(reason)
            // 有會議面板時鎖先留著：App 把面板上還沒送出去的動作送完才放（MeetingController.tick → autoStopped）
            Task { @MainActor in await self.stop(keepLock: self.keepLockOnAutoStop) }
        }
    }

    /// 錄音自己停下（寫檔失敗、磁碟快滿）時要不要先留著錄音鎖；留著的話 App 之後一定 releaseLock()。
    var keepLockOnAutoStop = false

    /// keepLock：聲音照樣立刻停、檔案照樣收好，只是錄音鎖先留著（App 要在放鎖前把會議面板上還沒送出去的動作送完；
    /// 引擎只在鎖指著這一場時才收那些動作）。留著的鎖之後一定要 releaseLock()。
    func stop(keepLock: Bool = false) async {
        guard state == .recording || state == .starting else { return }
        state = .stopping
        metadataTimer?.invalidate(); metadataTimer = nil
        watchdogTimer?.invalidate(); watchdogTimer = nil
        watcher.stop()
        for o in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(o) }
        workspaceObservers.removeAll()
        mic.stop()
        if let capture = system {
            system = nil
            // 拆聚合裝置與 tap 可能卡一下，不放在主執行緒。
            await Task.detached(priority: .userInitiated) { capture.stop() }.value
        }
        endedAt = Date()
        preventIdleSleep(false)
        log("session_stop", ["reason": stoppedReason ?? "使用者按停止"])
        let micStats = micTrack?.finish()
        let sysStats = systemTrack?.finish()
        bufferDump?.finish()
        _ = (micStats, sysStats)
        writeMetadata() // 先寫一次「已結束」，估計重複要花幾秒
        let dir = directory
        echo = await Task.detached(priority: .userInitiated) { Self.estimateEcho(dir) }.value
        state = .finished
        writeMetadata()
        if !keepLock { releaseLock() }
    }

    /// 放掉錄音鎖（stop(keepLock: true) 之後由 App 呼叫；重複呼叫沒關係）。
    func releaseLock() {
        try? FileManager.default.removeItem(at: lockURL)
    }

    // MARK: - 電腦聲音的建立與重建

    private func startSystem(reason: String) async {
        guard #available(macOS 14.4, *) else {
            systemError = "這台 Mac 的系統版本低於 14.4，只錄麥克風"
            log("system_unavailable_os", ["macos": ProcessInfo.processInfo.operatingSystemVersionString])
            return
        }
        let capture = SystemAudioCapture()
        capture.onChunk = { [weak track = systemTrack] in track?.ingest($0) }
        if SystemBufferDump.enabled {
            if bufferDump == nil { bufferDump = SystemBufferDump(directory: directory, part: part) }
            capture.onRawBuffer = { [dump = bufferDump] index, count, chunk in dump?.ingest(index, count, chunk) }
        }
        capture.onNeedsRestart = { [weak self] why in
            Task { @MainActor in self?.scheduleSystemRestart(why) }
        }
        systemStarting = true
        defer { systemStarting = false }
        do {
            try await Task.detached(priority: .userInitiated) { try capture.start() }.value
            guard state == .recording || state == .starting else {
                await Task.detached(priority: .userInitiated) { capture.stop() }.value
                return
            }
            system = capture
            systemError = nil
            if systemStartedAt == nil { systemStartedAt = Date() }
            log("system_started", ["reason": reason, "build": capture.build?.rawValue ?? "", "format": capture.formatDescription,
                                   "clock_device": capture.outputDeviceName, "tap_rate": capture.tapReportedRate,
                                   "device_rate": capture.deviceRate ?? NSNull()])
            log("system_tap_located", capture.tapLocation.dictionary.merging(["first_buffers": capture.firstBuffers], uniquingKeysWith: { a, _ in a }))
            if let bad = capture.rejectedDeviceRate {
                systemRateRejected += 1
                log("system_rate_out_of_range", ["device_rate": bad, "used": capture.format.mSampleRate])
            }
            if capture.rateMismatch {
                // 藍牙耳機通話模式的典型情況：tap 說 48 kHz、裝置實際跑 16 kHz。照裝置錄，記下來以便日後查。
                systemRateMismatches += 1
                log("system_rate_mismatch", ["tap_rate": capture.tapReportedRate, "device_rate": capture.deviceRate ?? 0,
                                             "clock_device": SystemAudioCapture.describe(SystemAudioCapture.defaultOutputDevice())])
            }
            systemTrack?.mark("system_started", detail: ["reason": reason, "format": capture.formatDescription])
        } catch {
            system = nil
            systemError = "\(error)"
            errors.append("電腦聲音（\(reason)）：\(error)")
            log("system_start_failed", ["reason": reason, "error": "\(error)"])
        }
    }

    private func scheduleSystemRestart(_ why: String) {
        guard state == .recording || state == .starting, !restartPending, !systemStarting else { return }
        restartPending = true
        // 裝置切換時常一次來好幾個通知；等半秒讓系統穩定再重建一次就好。
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 500_000_000)
            restartPending = false
            guard state == .recording else { return }
            systemRestarts += 1
            if let old = system {
                system = nil
                await Task.detached(priority: .userInitiated) { old.stop() }.value
            }
            guard state == .recording else { return }
            await startSystem(reason: why)
        }
    }

    private func outputDeviceChanged() {
        log("output_device_changed", ["output": SystemAudioCapture.describe(SystemAudioCapture.defaultOutputDevice())])
        scheduleSystemRestart("預設輸出裝置改變")
    }

    private func didWake() {
        log("system_did_wake", [:])
        micTrack?.mark("wake"); systemTrack?.mark("wake")
        mic.ensureRunning()
        scheduleSystemRestart("睡眠喚醒")
    }

    private func noteBluetoothInput() {
        guard let input = SystemAudioCapture.defaultInputDevice(), SystemAudioCapture.transportType(input) == "藍牙" else { return }
        log("bluetooth_mic_in_use", ["input": SystemAudioCapture.describe(input),
                                     "note": "藍牙耳機的麥克風一開，耳機會切到通話模式，耳機播出與麥克風的音質都會變差"])
    }

    // MARK: - 畫面用的狀態

    func status(_ kind: TrackKind) -> TrackStatus {
        let track = kind == .mic ? micTrack : systemTrack
        let error = kind == .mic ? micError : systemError
        let label = kind == .mic ? "麥克風" : "電腦聲音"
        guard let track, state != .idle else { return TrackStatus(line: "\(label)：尚未開始", levelDBFS: -120, hasSound: false) }
        let live = track.liveState
        let now = Date()
        let hasSound = live.lastSoundAt.map { now.timeIntervalSince($0) < 2 } ?? false
        if state == .finished || state == .stopping {
            return TrackStatus(line: "\(label)：已停止", levelDBFS: -120, hasSound: false)
        }
        if let error, live.lastChunkAt.map({ now.timeIntervalSince($0) > 2 }) ?? true {
            let line = kind == .system ? "電腦聲音：沒在錄，麥克風照常錄（原因：\(error)）" : "麥克風：\(error)"
            return TrackStatus(line: line, levelDBFS: -120, hasSound: false)
        }
        guard let last = live.lastChunkAt else {
            return TrackStatus(line: "\(label)：等待中…", levelDBFS: -120, hasSound: false)
        }
        if now.timeIntervalSince(last) > 2 {
            return TrackStatus(line: "\(label)：沒有收到資料", levelDBFS: -120, hasSound: false)
        }
        if hasSound { return TrackStatus(line: "\(label)：有收到聲音", levelDBFS: live.levelDBFS, hasSound: true) }
        let everHadSound = live.lastSoundAt != nil
        let hint: String
        switch kind {
        case .mic: hint = everHadSound ? "目前安靜" : "有連上，但還沒有聲音"
        case .system: hint = everHadSound ? "目前安靜" : "沒有聲音，麥克風照常錄（實體場合正常；線上會議時代表電腦沒在播，或還沒允許「系統音訊錄製」）"
        }
        return TrackStatus(line: "\(label)：\(hint)", levelDBFS: live.levelDBFS, hasSound: false)
    }

    // MARK: - session.json

    private func log(_ kind: String, _ detail: [String: Any]) {
        var e: [String: Any] = ["kind": kind, "at": ISO8601DateFormatter().string(from: Date()),
                                "t": (HostClock.seconds(from: startHost, to: HostClock.now()) * 1000).rounded() / 1000]
        for (k, v) in detail { e[k] = v }
        events.append(e)
    }

    func writeMetadata() {
        guard startedAt != nil else { return }
        var tracks: [String: Any] = [:]
        for (key, track) in [("mic", micTrack), ("system", systemTrack)] {
            guard let track, let data = try? JSONEncoder().encode(track.snapshot()),
                  var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            obj["interruptions"] = (obj["gaps"] as? Int ?? 0) + (obj["longBreaks"] as? Int ?? 0) + (obj["discontinuities"] as? Int ?? 0)
            tracks[key] = obj
        }
        if var m = tracks["mic"] as? [String: Any] { m["source_format"] = mic.formatDescription; m["error"] = micError ?? NSNull(); tracks["mic"] = m }
        if var s = tracks["system"] as? [String: Any] {
            s["source_format"] = system?.formatDescription ?? NSNull()
            s["capture_method"] = "Core Audio process tap（全部程式、排除自己、單聲道、不靜音）"
            s["aggregate_build"] = system?.build?.rawValue ?? NSNull()
            s["restarts"] = systemRestarts
            s["system_rate_mismatch"] = systemRateMismatches
            s["system_rate_out_of_range"] = systemRateRejected
            if let capture = system {
                var located = capture.tapLocation.dictionary
                located["first_buffers"] = capture.firstBuffers
                s["tap_buffer"] = located
            }
            if let dump = bufferDump { s["buffer_dump_files"] = dump.files }
            s["error"] = systemError ?? NSNull()
            tracks["system"] = s
        }
        let iso = ISO8601DateFormatter()
        let local = DateFormatter()
        local.locale = Locale(identifier: "zh_Hant_TW")
        local.dateFormat = "yyyy-MM-dd HH:mm:ss"
        var obj: [String: Any] = [
            "title": title,
            "started_local": startedAt.map { local.string(from: $0) } ?? NSNull(),
            "ended_local": endedAt.map { local.string(from: $0) } ?? NSNull(),
            "timezone": TimeZone.current.identifier,
            "stopped_reason": stoppedReason ?? NSNull(),
            "format_version": 1,
            "state": state == .finished ? "finished" : "recording",
            "app": Bundle.main.bundleIdentifier ?? "selftest",
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
            "started_at": startedAt.map { iso.string(from: $0) } ?? NSNull(),
            "ended_at": endedAt.map { iso.string(from: $0) } ?? NSNull(),
            "seconds": (elapsed * 10).rounded() / 10,
            "audio_format": "WAV、16 kHz、單聲道、16-bit PCM（兩條各一個檔）",
            "alignment": "兩條各有 <名稱>.timeline.jsonl：frame（檔案第幾個樣本）↔ host_ns（全系統時鐘，奈秒）",
            "tracks": tracks,
            "device_events": events,
            "errors": errors,
        ]
        if let echo, let data = try? JSONEncoder().encode(echo), let e = try? JSONSerialization.jsonObject(with: data) { obj["echo_estimate"] = e }
        obj["kind"] = kind
        obj["part"] = part
        if resuming { obj = Self.mergeResumed(previous: previous, current: obj, part: part) }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: directory.appendingPathComponent("session.json"), options: .atomic)
        }
    }

    /// 接著錄的 session.json：開始時間、標題沿用第一段；前幾段的軌道統計、事件、錯誤收在 previous_parts。
    nonisolated static func mergeResumed(previous: [String: Any], current: [String: Any], part: Int) -> [String: Any] {
        var obj = current
        for key in ["started_at", "started_local", "timezone", "kind"] { if let v = previous[key], !(v is NSNull) { obj[key] = v } }
        if (obj["title"] as? String ?? "").isEmpty, let t = previous["title"] { obj["title"] = t }
        var parts = previous["parts"] as? [[String: Any]] ?? []
        var earlier = previous
        for key in ["parts", "previous_parts"] { earlier.removeValue(forKey: key) }
        parts.removeAll { ($0["part"] as? Int) == part }
        var olderParts = previous["previous_parts"] as? [[String: Any]] ?? []
        if parts.isEmpty { parts.append(["part": previous["part"] as? Int ?? 0, "started_at": previous["started_at"] ?? NSNull()]) }
        let lastPart = previous["part"] as? Int ?? 0
        if !olderParts.contains(where: { ($0["part"] as? Int) == lastPart }) {
            olderParts.append(["part": lastPart, "tracks": earlier["tracks"] ?? NSNull(), "device_events": earlier["device_events"] ?? [],
                               "errors": earlier["errors"] ?? [], "state": earlier["state"] ?? NSNull(),
                               "recovered_seconds": earlier["recovered_seconds"] ?? NSNull()])
        }
        parts.append(["part": part, "started_at": current["started_at"] ?? NSNull(), "resumed_after_crash": true])
        obj["parts"] = parts
        obj["previous_parts"] = olderParts
        return obj
    }

    nonisolated static func estimateEcho(_ dir: URL) -> MeetingEchoEstimate.Result? {
        do {
            let maxFrames = MeetingTrack.outputRate * 60 * 20 // 只看前 20 分鐘，夠判斷
            let micURL = dir.appendingPathComponent("mic.wav"), sysURL = dir.appendingPathComponent("system.wav")
            let micSamples = try MeetingWAVFile.readSamples(micURL, maxFrames: maxFrames).samples
            let sysSamples = try MeetingWAVFile.readSamples(sysURL, maxFrames: maxFrames).samples
            guard !micSamples.isEmpty, !sysSamples.isEmpty else { return nil }
            let micTL = try MeetingTimeline(url: dir.appendingPathComponent("mic.timeline.jsonl"))
            let sysTL = try MeetingTimeline(url: dir.appendingPathComponent("system.timeline.jsonl"))
            guard let sys0 = sysTL.hostNanos(atFrame: 0), let micFrame = micTL.frame(atHostNanos: sys0) else { return nil }
            return MeetingEchoEstimate.estimate(mic: micSamples, system: sysSamples, sampleRate: MeetingTrack.outputRate, micOffsetFrames: Int(micFrame.rounded()))
        } catch { return nil }
    }
}


/// 除錯開關（預設關）：`defaults write ai.nelsen.ownvoice meetingSystemBufferDump -bool YES`。
/// 打開時電腦聲音的每一條緩衝區各自存成一個檔，跟 system.wav 放同一個資料夾，
/// 檔名 `_system-buffer1of2.wav`（接著錄的第 2 段是 `_system-buffer1of2.2.wav`），聽得出哪一條是什麼；
/// 檔名開頭是底線，會後整理不會當成一條聲音去辨識。關閉時擷取那邊連這個物件都不建。
final class SystemBufferDump {
    static var enabled: Bool { UserDefaults.standard.bool(forKey: "meetingSystemBufferDump") }
    private let directory: URL
    private let part: Int
    private var tracks: [String: MeetingTrack] = [:]
    private var failed: Set<String> = []
    private let lock = NSLock()

    init(directory: URL, part: Int) { self.directory = directory; self.part = part }

    static func name(_ index: Int, of count: Int) -> String { "_system-buffer\(index + 1)of\(count)" }

    var files: [String] { lock.lock(); defer { lock.unlock() }; return tracks.keys.sorted().map { MeetingTrack.fileStem($0, part: part) + ".wav" } }

    func ingest(_ index: Int, _ count: Int, _ chunk: MeetingAudioChunk) {
        let key = Self.name(index, of: count)
        lock.lock()
        var track = tracks[key]
        if track == nil, !failed.contains(key) {
            track = try? MeetingTrack(name: key, directory: directory, part: part)
            if let track { tracks[key] = track } else { failed.insert(key) }
        }
        lock.unlock()
        track?.ingest(chunk)
    }

    func finish() {
        lock.lock(); let all = Array(tracks.values); lock.unlock()
        for t in all { _ = t.finish() }
    }
}
