import AudioToolbox
import CoreAudio
import Foundation

/// 錄「這台 Mac 播出的所有聲音」（線上會議裡對方的聲音）。
///
/// 做法：Core Audio process tap（macOS 14.2 起的 API，這裡要求 14.4）。建一個「全部程式、排除自己」的
/// 單聲道 tap，掛進只有本程式看得到的聚合裝置，再從聚合裝置讀輸入。只需要「系統音訊錄製」權限，
/// 不會出現螢幕錄製提示；不裝虛擬音效卡。Info.plist 必須有 NSAudioCaptureUsageDescription。
///
/// 系統第一次對含 tap 的聚合裝置 AudioDeviceStart 時才跳允許視窗；沒有公開 API 能事先查詢權限。
/// 沒允許時不會報錯，只會一直收到靜音——所以上層要用「有沒有聲音」來提示使用者。
/// 類別本身在較舊的系統也能用（裝置查詢的小工具）；只有 start 需要 macOS 14.4。
final class SystemAudioCapture {
    enum Build: String { case withOutputDevice = "tap+預設輸出裝置當時鐘", tapOnly = "只有 tap" }

    var onChunk: ((MeetingAudioChunk) -> Void)?
    /// 擷取來源自己發現要重建時（tap 格式變了、時鐘裝置不見了）通知上層。
    var onNeedsRestart: ((String) -> Void)?

    private(set) var build: Build?
    /// 實際拿來解讀緩衝區的格式：取樣率以聚合裝置的 nominal rate 為準（見 SystemAudioFormat）。
    private(set) var format = AudioStreamBasicDescription()
    /// tap 自己回報的取樣率與聚合裝置實際跑的取樣率；兩者不同時上層記成 system_rate_mismatch。
    private(set) var tapReportedRate: Double = 0
    private(set) var deviceRate: Double?
    /// 裝置回報的取樣率超出合理範圍（8 kHz–384 kHz）時不採用，記在這裡（上層寫進事件紀錄）。
    private(set) var rejectedDeviceRate: Double?
    /// 聚合裝置的輸入裡哪一條是 tap、怎麼判定的、每一條串流的格式（寫進 session.json）。
    private(set) var tapLocation = SystemAudioFormat.TapLocation(start: nil, reason: "還沒開始", streams: [])
    /// 第一次收到資料時每一條緩衝區的聲道數與幀數（寫進 session.json，對照上面的判定）。
    var firstBuffers: [[String: Int]] { layoutLock.lock(); defer { layoutLock.unlock() }; return firstLayout }
    private var firstLayout: [[String: Int]] = []
    private let layoutLock = NSLock()
    /// 除錯用：每一條緩衝區各自交出去（第幾條、共幾條、內容）。nil 時（預設）IO 這邊什麼都不多做。
    var onRawBuffer: ((Int, Int, MeetingAudioChunk) -> Void)?
    private var tapFormat = AudioStreamBasicDescription()
    private(set) var outputDeviceName = ""
    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "ownvoice.meeting.system-io", qos: .userInteractive)
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    var isRunning: Bool { procID != nil }

    @available(macOS 14.4, *)
    func start() throws {
        guard !isRunning else { return }
        do { try startInternal() } catch { stop(); throw error }
    }

    @available(macOS 14.4, *)
    private func startInternal() throws {
        // 1. tap：全部程式、排除自己（以後搬進 App 時，自己的提示音不會被錄進去）。
        let exclude = Self.processObject(for: getpid()).map { [$0] } ?? []
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: exclude)
        description.name = "原聲會議錄音"
        description.uuid = UUID()
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tap), "建立電腦聲音擷取（process tap）失敗")
        tapID = tap

        var address = Self.address(kAudioTapPropertyFormat)
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &tapFormat), "讀取電腦聲音格式失敗")
        tapReportedRate = tapFormat.mSampleRate
        format = tapFormat

        // 2. 聚合裝置：先用預設輸出裝置當時鐘（AudioCap 的做法）；不行就只放 tap（audiotee 的做法）。
        let outputID = Self.defaultOutputDevice()
        let outputUID = outputID.flatMap { Self.stringProperty($0, kAudioDevicePropertyDeviceUID) }
        outputDeviceName = outputID.flatMap { Self.stringProperty($0, kAudioObjectPropertyName) } ?? "未知"
        let tapEntry: [String: Any] = [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
        var attempts: [(Build, [String: Any])] = []
        if let outputUID {
            attempts.append((.withOutputDevice, [
                kAudioAggregateDeviceNameKey: "原聲會議錄音",
                kAudioAggregateDeviceUIDKey: UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: outputUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
                kAudioAggregateDeviceTapListKey: [tapEntry],
            ]))
        }
        attempts.append((.tapOnly, [
            kAudioAggregateDeviceNameKey: "原聲會議錄音",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: false,
            kAudioAggregateDeviceSubDeviceListKey: [] as [Any],
            kAudioAggregateDeviceTapListKey: [tapEntry],
        ]))
        // 3. 每種建法都走到「開始讀取」為止；任何一步失敗就拆掉換下一種。
        var failures: [String] = []
        for (kind, dict) in attempts {
            do {
                try openAggregate(dict, subDevice: kind == .withOutputDevice ? outputID : nil)
                build = kind
                break
            } catch {
                failures.append("\(kind.rawValue)：\(error)")
                closeAggregate()
            }
        }
        if build == nil {
            throw MeetingAudioError.other("電腦聲音開不起來（" + failures.joined(separator: "；") + "）")
        }

        // 4. 監聽：真的變了才重建（同一個通知常來好幾次）。聚合裝置的取樣率變了（藍牙耳機進出通話模式）、
        //    tap 的格式變了、時鐘裝置被拔掉或改取樣率。
        let usedRate = format.mSampleRate, usedTapRate = tapFormat.mSampleRate, usedChannels = tapFormat.mChannelsPerFrame
        listen(aggregateID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
            guard let self, let r = Self.nominalSampleRate(self.aggregateID), SystemAudioFormat.plausibleRate(r), r != usedRate else { return }
            self.onNeedsRestart?("錄音裝置的取樣率改成 \(Int(r)) Hz")
        }
        listen(tapID, kAudioTapPropertyFormat) { [weak self] in
            guard let self, let f = Self.tapFormat(self.tapID), f.mSampleRate != usedTapRate || f.mChannelsPerFrame != usedChannels else { return }
            self.onNeedsRestart?("電腦聲音格式改變")
        }
        if build == .withOutputDevice, let outputID {
            listen(outputID, kAudioDevicePropertyDeviceIsAlive) { [weak self] in self?.onNeedsRestart?("輸出裝置不見了") }
            listen(outputID, kAudioDevicePropertyNominalSampleRate) { [weak self] in
                guard let r = Self.nominalSampleRate(outputID), SystemAudioFormat.plausibleRate(r), r != usedRate else { return }
                self?.onNeedsRestart?("輸出裝置取樣率改變")
            }
        }
    }

    static func tapFormat(_ tap: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = Self.address(kAudioTapPropertyFormat)
        var f = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        return AudioObjectGetPropertyData(tap, &address, 0, nil, &size, &f) == noErr && f.mSampleRate > 0 ? f : nil
    }

    /// 建聚合裝置、掛讀取程序、開始。IO block 在自己的佇列上跑，只複製資料交給上層，不在這裡寫檔。
    private func openAggregate(_ dict: [String: Any], subDevice: AudioObjectID?) throws {
        var agg = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg), "建立錄音用的聚合裝置失敗")
        aggregateID = agg
        // 緩衝區是照聚合裝置的時鐘來的：藍牙耳機開了麥克風時裝置跑 16 kHz，tap 卻可能還說 48 kHz；
        // 照 tap 的標籤會把對方的聲音錄成三倍速（Yogurt issue #23 踩過）。以裝置實際的取樣率為準。
        let reported = Self.nominalSampleRate(agg)
        deviceRate = reported.flatMap { SystemAudioFormat.plausibleRate($0) ? $0 : nil }
        rejectedDeviceRate = reported.flatMap { $0 > 0 && !SystemAudioFormat.plausibleRate($0) ? $0 : nil }
        format = SystemAudioFormat.effective(tap: tapFormat, deviceRate: deviceRate)
        // 哪一條是 tap：聚合裝置的每一條輸入串流，跟子裝置（時鐘用的輸出裝置）自己的輸入串流逐條比對；
        // 比得上的是裝置自己的輸入（例如耳機麥克風），剩下的才是 tap。比不出來才退回「最後一條」。
        let streams = Self.inputStreams(agg)
        let deviceStreams = subDevice.map { Self.inputStreams($0) } ?? []
        tapLocation = SystemAudioFormat.locateTap(aggregate: streams, subDevice: deviceStreams, need: SystemAudioFormat.buffersNeeded(format))
        layoutLock.lock(); firstLayout = []; layoutLock.unlock()
        let streamFormat = format
        let tapStart = tapLocation.start
        var proc: AudioDeviceIOProcID?
        try check(AudioDeviceCreateIOProcIDWithBlock(&proc, aggregateID, ioQueue) { [weak self] _, inputData, inputTime, _, _ in
            guard let self else { return }
            let host = inputTime.pointee.mFlags.contains(.hostTimeValid) ? inputTime.pointee.mHostTime : HostClock.now()
            self.noteFirstLayout(inputData, streamFormat)
            if let chunk = SystemAudioFormat.chunk(from: inputData, format: streamFormat, hostTime: host, tapStart: tapStart) { self.onChunk?(chunk) }
            if let raw = self.onRawBuffer {
                let parts = SystemAudioFormat.eachBuffer(from: inputData, format: streamFormat, hostTime: host)
                for (i, c) in parts.enumerated() { if let c { raw(i, parts.count, c) } }
            }
        }, "建立電腦聲音讀取程序失敗")
        procID = proc
        // 這一步會觸發「系統音訊錄製」允許視窗（第一次）。
        try check(AudioDeviceStart(aggregateID, procID), "開始讀取電腦聲音失敗")
    }

    private func noteFirstLayout(_ list: UnsafePointer<AudioBufferList>, _ format: AudioStreamBasicDescription) {
        layoutLock.lock(); defer { layoutLock.unlock() }
        guard firstLayout.isEmpty else { return }
        firstLayout = SystemAudioFormat.layout(of: list, format: format)
    }

    /// 裝置的每一條輸入串流：聲道數（虛擬格式）、取樣率、終端類型、延遲。
    static func inputStreams(_ device: AudioObjectID) -> [SystemAudioFormat.StreamInfo] {
        var address = Self.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { stream in
            var f = AudioStreamBasicDescription()
            var a = Self.address(kAudioStreamPropertyVirtualFormat)
            var fs = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            let ok = AudioObjectGetPropertyData(stream, &a, 0, nil, &fs, &f) == noErr
            func u32(_ sel: AudioObjectPropertySelector) -> UInt32? {
                var a = Self.address(sel); var v = UInt32(0); var s = UInt32(4)
                return AudioObjectGetPropertyData(stream, &a, 0, nil, &s, &v) == noErr ? v : nil
            }
            return SystemAudioFormat.StreamInfo(channels: ok ? Int(f.mChannelsPerFrame) : 0, rate: ok ? f.mSampleRate : 0,
                                                terminal: u32(kAudioStreamPropertyTerminalType), latency: u32(kAudioStreamPropertyLatency))
        }
    }

    private func closeAggregate() {
        if aggregateID != kAudioObjectUnknown {
            if let procID { AudioDeviceStop(aggregateID, procID); AudioDeviceDestroyIOProcID(aggregateID, procID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        procID = nil; aggregateID = kAudioObjectUnknown
    }

    func stop() {
        for (object, address, block) in listeners {
            var a = address
            AudioObjectRemovePropertyListenerBlock(object, &a, ioQueue, block)
        }
        listeners.removeAll()
        closeAggregate()
        if tapID != kAudioObjectUnknown, #available(macOS 14.4, *) { AudioHardwareDestroyProcessTap(tapID) }
        tapID = kAudioObjectUnknown
    }

    deinit { stop() }

    var formatDescription: String {
        let base = "\(Int(format.mSampleRate)) Hz、\(format.mChannelsPerFrame) 聲道"
        return rateMismatch ? base + "（tap 回報 \(Int(tapReportedRate)) Hz，以裝置為準）" : base
    }

    var rateMismatch: Bool { tapReportedRate > 0 && format.mSampleRate != tapReportedRate }

    // MARK: - Core Audio 小工具

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ action: @escaping () -> Void) {
        var address = Self.address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
        if AudioObjectAddPropertyListenerBlock(object, &address, ioQueue, block) == noErr {
            listeners.append((object, address, block))
        }
    }

    private func check(_ status: OSStatus, _ message: String) throws {
        if status != noErr { throw MeetingAudioError.coreAudio(message, status) }
    }

    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func processObject(for pid: pid_t) -> AudioObjectID? {
        var address = Self.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = pid
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                                                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }

    static func defaultOutputDevice() -> AudioObjectID? { defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) }
    static func defaultInputDevice() -> AudioObjectID? { defaultDevice(kAudioHardwarePropertyDefaultInputDevice) }

    private static func defaultDevice(_ selector: AudioObjectPropertySelector) -> AudioObjectID? {
        var address = Self.address(selector)
        var device = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    static func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = Self.address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    static func nominalSampleRate(_ object: AudioObjectID) -> Double? {
        var address = Self.address(kAudioDevicePropertyNominalSampleRate)
        var rate = Float64(0)
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &rate) == noErr else { return nil }
        return rate
    }

    static func transportType(_ object: AudioObjectID) -> String {
        var address = Self.address(kAudioDevicePropertyTransportType)
        var t = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &t) == noErr else { return "未知" }
        switch t {
        case kAudioDeviceTransportTypeBuiltIn: return "內建"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "藍牙"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort: return "螢幕"
        case kAudioDeviceTransportTypeVirtual: return "虛擬"
        case kAudioDeviceTransportTypeAggregate: return "聚合"
        default: return "其他"
        }
    }

    /// 給事件紀錄用：「名稱（藍牙，24000 Hz）」
    static func describe(_ device: AudioObjectID?) -> String {
        guard let device else { return "無" }
        let name = stringProperty(device, kAudioObjectPropertyName) ?? "未知裝置"
        let rate = nominalSampleRate(device).map { "\(Int($0)) Hz" } ?? "取樣率未知"
        return "\(name)（\(transportType(device))，\(rate)）"
    }
}

/// 電腦聲音的格式判斷與緩衝區取用，抽出來讓沒有權限、沒有耳機的測試也能用合成的緩衝區驗。
enum SystemAudioFormat {
    /// 解讀緩衝區用的格式：聲道與樣本型態照 tap，取樣率照聚合裝置實際跑的（讀不到才信 tap）。
    static func effective(tap: AudioStreamBasicDescription, deviceRate: Double?) -> AudioStreamBasicDescription {
        var f = tap
        if let r = deviceRate, plausibleRate(r) { f.mSampleRate = r }
        return f
    }

    /// 裝置回報的取樣率要在這個範圍內才信（壞掉的驅動可能回 0、1 或天文數字）。
    static let rateRange: ClosedRange<Double> = 8_000...384_000
    static func plausibleRate(_ r: Double) -> Bool { rateRange.contains(r) }

    /// tap 要幾條緩衝區：非交錯是每個聲道一條，交錯是一條。
    static func buffersNeeded(_ format: AudioStreamBasicDescription) -> Int {
        format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0 ? max(1, Int(format.mChannelsPerFrame)) : 1
    }

    struct StreamInfo: Equatable {
        var channels: Int
        var rate: Double
        var terminal: UInt32?
        var latency: UInt32?
        var dictionary: [String: Any] {
            ["channels": channels, "rate": rate, "terminal_type": terminal.map { Int($0) } ?? NSNull(), "latency_frames": latency.map { Int($0) } ?? NSNull()]
        }
        /// 聚合裝置轉出來的子裝置串流，聲道數、終端類型、延遲都跟子裝置自己那條一樣（2026-11 在這台 Mac 實測：
        /// 內建麥克風那條是終端類型 513、延遲 1439，tap 那條是 0、0）。
        func sameSource(as other: StreamInfo) -> Bool {
            channels == other.channels && terminal != nil && terminal == other.terminal && latency == other.latency
        }
    }

    struct TapLocation {
        /// tap 從第幾條緩衝區開始（0 起算）；nil＝用最後幾條（舊做法）。
        var start: Int?
        var reason: String
        var streams: [StreamInfo]
        var dictionary: [String: Any] {
            ["tap_buffer_start": start ?? NSNull(), "reason": reason, "streams": streams.map { $0.dictionary }]
        }
    }

    /// 判定 tap 在聚合裝置輸入的哪幾條。Apple 沒有文件寫緩衝區的排列順序，所以不假設順序：
    /// 1. 只有 tap 那幾條 → 就是它。
    /// 2. 子裝置自己的輸入串流在聚合裝置裡連續出現一次（聲道數、終端類型、延遲都對得上），剩下剛好是 tap 要的條數 → 剩下的是 tap。
    /// 3. 剛好有 need 條連續的串流「終端類型與延遲都是 0」、其餘都不是 → 那幾條是 tap（tap 沒有實體終端）。
    /// 4. 都認不出來 → 退回最後幾條。
    static func locateTap(aggregate: [StreamInfo], subDevice: [StreamInfo], need: Int) -> TapLocation {
        let n = aggregate.count
        if n == need { return TapLocation(start: 0, reason: "聚合裝置只有 tap 的串流", streams: aggregate) }
        guard n > need else { return TapLocation(start: nil, reason: "讀不到聚合裝置的串流（\(n) 條），用最後一條", streams: aggregate) }
        if !subDevice.isEmpty, subDevice.count + need == n {
            var hits: [Int] = []
            for k in 0...(n - subDevice.count) where zip(aggregate[k..<(k + subDevice.count)], subDevice).allSatisfy({ $0.sameSource(as: $1) }) {
                hits.append(k)
            }
            if hits.count == 1 {
                let k = hits[0]
                if k == need || k == 0 {   // tap 那幾條要連在一起：在子裝置之前或之後
                    let start = k == 0 ? subDevice.count : 0
                    return TapLocation(start: start, reason: "比對子裝置的輸入串流（\(subDevice.count) 條），tap 在第 \(start + 1) 條", streams: aggregate)
                }
            }
        }
        let blank = aggregate.indices.filter { aggregate[$0].terminal == 0 && aggregate[$0].latency == 0 }
        if blank.count == need, let first = blank.first, blank == Array(first..<(first + need)) {
            return TapLocation(start: first, reason: "沒有實體終端的串流是 tap，在第 \(first + 1) 條", streams: aggregate)
        }
        return TapLocation(start: nil, reason: "認不出哪一條是 tap，用最後一條", streams: aggregate)
    }

    /// 每一條緩衝區的聲道數與幀數（記錄用）。
    static func layout(of list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription) -> [[String: Int]] {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let bytes = max(1, Int(format.mBitsPerChannel) / 8)
        return buffers.map { b in ["channels": Int(b.mNumberChannels), "frames": Int(b.mDataByteSize) / (bytes * max(1, Int(b.mNumberChannels)))] }
    }

    /// 除錯用：每一條緩衝區各自轉成單聲道（照自己的聲道數），讓人能分別聽。
    static func eachBuffer(from list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription, hostTime: UInt64) -> [MeetingAudioChunk?] {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let bytes = UInt32(max(1, Int(format.mBitsPerChannel) / 8))
        return buffers.map { b in
            var f = format
            f.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved
            f.mChannelsPerFrame = max(1, b.mNumberChannels)
            f.mBytesPerFrame = bytes * f.mChannelsPerFrame
            f.mBytesPerPacket = f.mBytesPerFrame
            let one = AudioBufferList.allocate(maximumBuffers: 1)
            defer { free(one.unsafeMutablePointer) }
            one[0] = b
            return MeetingAudioChunk.from(one.unsafePointer, format: f, hostTime: hostTime)
        }
    }

    /// 從聚合裝置的輸入取出 tap 那一條。用輸出裝置當時鐘時，裝置自己的輸入（例如 AirPods 通話模式的麥克風）
    /// 會排在前面、tap 在最後；以前把全部緩衝區平均，會把耳機麥克風混進電腦聲音。
    /// tapStart：判定出來的 tap 起始條（見 locateTap）；nil 時用最後幾條。
    static func chunk(from list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription, hostTime: UInt64, tapStart: Int? = nil) -> MeetingAudioChunk? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let channels = max(1, Int(format.mChannelsPerFrame))
        let need = nonInterleaved ? channels : 1
        let perBuffer = nonInterleaved ? 1 : channels
        guard buffers.count >= need else { return nil }
        if buffers.count == need { return MeetingAudioChunk.from(list, format: format, hostTime: hostTime) }
        let tail: [AudioBuffer]
        if let start = tapStart, start >= 0, start + need <= buffers.count { tail = Array(buffers[start..<(start + need)]) }
        else { tail = Array(buffers.suffix(need)) }
        guard tail.allSatisfy({ Int($0.mNumberChannels) == perBuffer }) else { return nil }
        let own = AudioBufferList.allocate(maximumBuffers: need)
        defer { free(own.unsafeMutablePointer) }
        for (i, b) in tail.enumerated() { own[i] = b }
        return MeetingAudioChunk.from(own.unsafePointer, format: format, hostTime: hostTime)
    }
}

/// 監聽系統層級的預設輸入／輸出裝置改變。
final class DefaultDeviceWatcher {
    private var installed: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let queue = DispatchQueue(label: "ownvoice.meeting.device-watch")

    func start(output: @escaping () -> Void, input: @escaping () -> Void) {
        add(kAudioHardwarePropertyDefaultOutputDevice, output)
        add(kAudioHardwarePropertyDefaultInputDevice, input)
    }

    private func add(_ selector: AudioObjectPropertySelector, _ action: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
            installed.append((address, block))
        }
    }

    func stop() {
        for (address, block) in installed {
            var a = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, queue, block)
        }
        installed.removeAll()
    }

    deinit { stop() }
}
