import AVFoundation
import Foundation

/// 麥克風一條，獨立於電腦聲音。用 AVAudioEngine 的輸入節點；系統換輸入裝置
/// （插耳機、AirPods 連上）時 AVAudioEngine 會停下並送出設定變更通知，這裡收到就換一個全新的引擎重開。
/// 引擎的建立、重開、重試都在自己的背景佇列上做，不佔主執行緒（fn 攔截器在主執行緒上，不能被拖慢）。
final class MicrophoneCapture {
    enum Permission { case granted, denied, undetermined }

    var onChunk: ((MeetingAudioChunk) -> Void)?
    /// 重開後的新格式（給事件紀錄）；失敗時帶錯誤訊息。
    var onReconfigured: ((String, Error?) -> Void)?

    private let queue = DispatchQueue(label: "ownvoice.meeting.mic", qos: .userInitiated)
    // 以下狀態只在 queue 上讀寫。
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    /// 上層要它錄（start 之後、stop 之前）；_running 是現在真的有在錄。
    private var wanted = false
    private var _running = false
    private var _format = ""
    private var retryAttempt = 0
    private var retryGeneration = 0
    private var retryScheduled = false

    var formatDescription: String { queue.sync { _format } }
    var running: Bool { queue.sync { _running } }

    /// 重開失敗後第幾次重試要等多久：2、4、8、16 秒，之後每 30 秒。
    static func retryDelay(attempt: Int) -> TimeInterval { min(30, 2 * pow(2, Double(max(0, attempt)))) }

    static var permission: Permission {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return .granted
        case .notDetermined: return .undetermined
        default: return .denied
        }
    }

    /// 第一次會跳「麥克風」允許視窗。
    static func requestPermission() async -> Bool {
        switch permission {
        case .granted: return true
        case .denied: return false
        case .undetermined:
            return await withCheckedContinuation { c in AVCaptureDevice.requestAccess(for: .audio) { c.resume(returning: $0) } }
        }
    }

    func start() throws {
        try queue.sync {
            guard !wanted else { return }
            wanted = true
            do { try startFreshEngine() } catch { wanted = false; throw error }
        }
    }

    /// 每次都建一個全新的 AVAudioEngine，tap 不指定格式（交給輸入節點自己決定）。
    /// 換裝置（例如 AirPods 切到通話模式）後沿用舊引擎、用舊格式重裝 tap，會丟出 Objective-C 例外，
    /// Swift 接不到、整個 App 當掉；全新引擎＋不指定格式就不會有「格式不符」這回事。只在 queue 上呼叫。
    private func startFreshEngine() throws {
        teardownEngine()
        let fresh = AVAudioEngine()
        let input = fresh.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw MeetingAudioError.other("找不到可用的麥克風（輸入裝置沒有聲道）")
        }
        _format = "\(Int(format.sampleRate)) Hz、\(format.channelCount) 聲道"
        input.installTap(onBus: 0, bufferSize: 4096, format: nil) { [weak self] buffer, time in
            let host = time.isHostTimeValid ? time.hostTime : HostClock.now()
            if let chunk = MeetingAudioChunk.from(buffer, hostTime: host) { self?.onChunk?(chunk) }
        }
        fresh.prepare()
        do { try fresh.start() } catch {
            input.removeTap(onBus: 0)
            throw MeetingAudioError.other("麥克風開不起來：\(error.localizedDescription)")
        }
        engine = fresh
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: fresh, queue: nil) { [weak self] _ in
            self?.queue.async { self?.restart() }
        }
        _running = true
    }

    private func teardownEngine() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        _running = false
    }

    /// 裝置改變、睡眠喚醒、或資料停了：換一個全新的引擎重開。失敗就照 retryDelay 逐次拉長間隔再試，直到成功或被停止。
    /// 只在 queue 上呼叫。
    private func restart() {
        guard wanted else { return }
        retryScheduled = false
        do {
            try startFreshEngine()
            retryAttempt = 0
            onReconfigured?(_format, nil)
        } catch {
            _running = false
            onReconfigured?(_format, error)
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard wanted, !retryScheduled else { return }
        retryScheduled = true
        let delay = Self.retryDelay(attempt: retryAttempt)
        retryAttempt += 1
        let generation = retryGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, generation == self.retryGeneration, self.retryScheduled else { return }
            self.restart()
        }
    }

    /// 睡眠喚醒或資料停了時呼叫：引擎沒在跑（或已經不在）、也沒有排好的重試，就在背景重開。
    func ensureRunning() {
        queue.async { [weak self] in
            guard let self, self.wanted, !self.retryScheduled, self.engine?.isRunning != true else { return }
            self.restart()
        }
    }

    /// 測試用：模擬裝置改變（不需要真的拔耳機）。
    func simulateConfigurationChangeForTesting() { queue.async { [weak self] in self?.restart() } }

    func stop() {
        queue.sync {
            wanted = false
            retryScheduled = false
            retryGeneration += 1
            retryAttempt = 0
            teardownEngine()
        }
    }
}
