import AVFoundation
import Foundation

/// mach host time（全系統共用、睡眠時不前進）與秒的換算。兩條聲音的對齊都靠它。
enum HostClock {
    private static let timebase: mach_timebase_info_data_t = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return t }()
    static func now() -> UInt64 { mach_absolute_time() }
    static func nanos(_ host: UInt64) -> UInt64 { host &* UInt64(timebase.numer) / UInt64(timebase.denom) }
    static func host(nanos: UInt64) -> UInt64 { nanos &* UInt64(timebase.denom) / UInt64(timebase.numer) }
    static func seconds(from a: UInt64, to b: UInt64) -> Double {
        b >= a ? Double(nanos(b - a)) / 1e9 : -Double(nanos(a - b)) / 1e9
    }
}

/// 擷取端送進來的一段聲音：已經混成單聲道的 Float、原始取樣率、第一個樣本的 host time。
struct MeetingAudioChunk {
    var samples: [Float]
    var sampleRate: Double
    var hostTime: UInt64

    /// 從 Core Audio 的 AudioBufferList 取出（支援交錯與非交錯、Float32 或 Int16），平均混成單聲道。
    /// maxFrames：呼叫端知道的實際樣本數（AVAudioPCMBuffer 的 frameLength）；緩衝區的位元組數可能比它大，多出的部分不能讀。
    static func from(_ list: UnsafePointer<AudioBufferList>, format: AudioStreamBasicDescription, hostTime: UInt64, maxFrames: Int? = nil) -> MeetingAudioChunk? {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate > 0, buffers.count > 0 else { return nil }
        let isFloat = format.mFormatFlags & kAudioFormatFlagIsFloat != 0
        let nonInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let bits = Int(format.mBitsPerChannel)
        guard (isFloat && bits == 32) || (!isFloat && bits == 16) else { return nil }
        let bytesPerSample = bits / 8
        let channelsPerBuffer = nonInterleaved ? 1 : max(1, Int(format.mChannelsPerFrame))
        let totalChannels = nonInterleaved ? buffers.count : channelsPerBuffer
        var frames = Int(buffers[0].mDataByteSize) / (bytesPerSample * channelsPerBuffer)
        if let maxFrames { frames = min(frames, maxFrames) }
        guard frames > 0 else { return nil }
        var mono = [Float](repeating: 0, count: frames)
        for buffer in buffers {
            guard let data = buffer.mData else { continue }
            let available = Int(buffer.mDataByteSize) / (bytesPerSample * channelsPerBuffer)
            let n = min(frames, available)
            if isFloat {
                let p = data.assumingMemoryBound(to: Float.self)
                for f in 0..<n { for c in 0..<channelsPerBuffer { mono[f] += p[f * channelsPerBuffer + c] } }
            } else {
                let p = data.assumingMemoryBound(to: Int16.self)
                for f in 0..<n { for c in 0..<channelsPerBuffer { mono[f] += Float(p[f * channelsPerBuffer + c]) / 32768 } }
            }
        }
        if totalChannels > 1 { let k = 1 / Float(totalChannels); for i in 0..<frames { mono[i] *= k } }
        return MeetingAudioChunk(samples: mono, sampleRate: format.mSampleRate, hostTime: hostTime)
    }

    static func from(_ buffer: AVAudioPCMBuffer, hostTime: UInt64) -> MeetingAudioChunk? {
        from(buffer.audioBufferList, format: buffer.format.streamDescription.pointee, hostTime: hostTime, maxFrames: Int(buffer.frameLength))
    }
}

/// 一條聲音（麥克風或電腦聲音）：轉 16 kHz、量音量、補中斷、寫檔、寫對齊用的時間軸。
/// 擷取端可在任何執行緒呼叫 `ingest`；實際處理在自己的序列佇列上做，不卡住音訊執行緒。
final class MeetingTrack {
    struct Stats: Codable {
        var file: String
        var timeline: String
        var seconds: Double
        var averageDBFS: Double
        var peakDBFS: Double
        var secondsWithSound: Double
        var chunks: Int
        var gaps: Int
        var gapSecondsPadded: Double
        var longBreaks: Int
        var discontinuities: Int
        var formatChanges: Int
        /// 擷取端送來超過 ±1（寫檔時會被夾住）的樣本數，與不是數字（NaN／無限大，寫成 0）的樣本數。
        var clippedSamples: Int
        var invalidSamples: Int
        var errors: [String]
    }

    struct Live { var levelDBFS: Double; var peakDBFS: Double; var lastChunkAt: Date?; var lastSoundAt: Date?; var seconds: Double }

    static let outputRate = 16_000
    static let silenceDBFS = -50.0
    /// 中斷短於這個值就補靜音讓檔案時間連續；更長（例如睡眠）只記事件，對齊靠時間軸。
    static let maxPaddedGap = 30.0

    let name: String
    let directory: URL
    private let queue: DispatchQueue
    private let writer: MeetingWAVWriter
    private let timeline: FileHandle
    private var converter: AVAudioConverter?
    private var converterRate: Double = 0
    private let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(MeetingTrack.outputRate), channels: 1, interleaved: false)!
    private var expectedNextHost: UInt64?
    private var lastAnchorFrame: Int64 = -Int64(MeetingTrack.outputRate)
    private var sumSquares = 0.0, sampleCount = 0.0, peak: Float = 0, soundSeconds = 0.0
    private var stats: Stats
    private var live = Live(levelDBFS: -120, peakDBFS: -120, lastChunkAt: nil, lastSoundAt: nil, seconds: 0)
    private let lock = NSLock()
    private var closed = false

    /// part：當掉後接著錄的第幾段（0 是第一次），檔名 mic.wav、mic.1.wav…，時間軸也各自一份。
    init(name: String, directory: URL, part: Int = 0) throws {
        self.name = name
        self.directory = directory
        queue = DispatchQueue(label: "ownvoice.meeting.track.\(name)")
        let stem = Self.fileStem(name, part: part)
        let wav = directory.appendingPathComponent("\(stem).wav")
        let tl = directory.appendingPathComponent("\(stem).timeline.jsonl")
        writer = try MeetingWAVWriter(url: wav, sampleRate: Self.outputRate)
        // 時間軸也一樣：已經存在就不覆蓋（O_EXCL）。
        let tfd = open(tl.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard tfd >= 0 else { throw MeetingAudioError.file("無法建立 \(tl.lastPathComponent)（\(errno == EEXIST ? "檔案已經存在，不覆蓋" : String(cString: strerror(errno)))）") }
        timeline = FileHandle(fileDescriptor: tfd, closeOnDealloc: true)
        stats = Stats(file: wav.lastPathComponent, timeline: tl.lastPathComponent, seconds: 0, averageDBFS: -120, peakDBFS: -120,
                      secondsWithSound: 0, chunks: 0, gaps: 0, gapSecondsPadded: 0, longBreaks: 0, discontinuities: 0, formatChanges: 0,
                      clippedSamples: 0, invalidSamples: 0, errors: [])
    }

    static func fileStem(_ name: String, part: Int) -> String { part == 0 ? name : "\(name).\(part)" }

    var liveState: Live { lock.lock(); defer { lock.unlock() }; return live }
    private var fatal: String?
    /// 寫檔失敗（磁碟滿、檔案被移走）後就不再寫，交給上層停止整場。
    var fatalError: String? { lock.lock(); defer { lock.unlock() }; return fatal }

    func ingest(_ chunk: MeetingAudioChunk) {
        queue.async { [weak self] in self?.process(chunk) }
    }

    /// 記一筆事件到這條的時間軸（裝置變更、睡眠等）。
    func mark(_ event: String, detail: [String: Any] = [:]) {
        let host = HostClock.now()
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            var line: [String: Any] = ["event": event, "frame": self.writer.framesWritten, "host_ns": HostClock.nanos(host), "wall": Date().timeIntervalSince1970]
            for (k, v) in detail { line[k] = v }
            self.writeLine(line)
            // 擷取來源重建後，下一段的時間可能不連續；讓下一段自動補靜音或記長中斷。
        }
    }

    /// 只給自測用：讓之後的寫入失敗（模擬磁碟滿、檔案被拿走）。
    func simulateWriteFailureForTesting() { queue.sync { writer.abandonForTesting() } }

    func finish() -> Stats {
        queue.sync {
            guard !closed else { return }
            flushConverter()
            writer.close()
            try? timeline.synchronize()
            try? timeline.close()
            closed = true
        }
        return snapshot()
    }

    func snapshot() -> Stats {
        queue.sync {
            var s = stats
            s.seconds = Double(writer.framesWritten) / Double(Self.outputRate)
            s.averageDBFS = sampleCount > 0 ? Self.db(sqrt(sumSquares / sampleCount)) : -120
            s.peakDBFS = Self.db(Double(peak))
            s.secondsWithSound = soundSeconds
            return s
        }
    }

    // MARK: - 佇列上的處理

    private func process(_ raw: MeetingAudioChunk) {
        guard !closed, !raw.samples.isEmpty, fatalError == nil else { return }
        // 0. 先把樣本收進檔案能表示的範圍（±1）。擷取端給的是 Float，可能超過 ±1 或混入 NaN；
        //    以前音量用未夾住的值算，session.json 的 peakDBFS 會出現正數（例如 22.0），檔案裡卻不可能有。
        var chunk = raw
        var clipped = 0, invalid = 0
        for i in chunk.samples.indices {
            let v = chunk.samples[i]
            if !v.isFinite { chunk.samples[i] = 0; invalid += 1 }
            else if v > 1 { chunk.samples[i] = 1; clipped += 1 }
            else if v < -1 { chunk.samples[i] = -1; clipped += 1 }
        }
        stats.clippedSamples += clipped
        stats.invalidSamples += invalid
        stats.chunks += 1
        let duration = Double(chunk.samples.count) / chunk.sampleRate

        // 1. 時間連續性：跟上一段的結尾比。
        if let expected = expectedNextHost {
            let delta = HostClock.seconds(from: expected, to: chunk.hostTime)
            if delta > 0.1 {
                if delta <= Self.maxPaddedGap {
                    flushConverter()
                    stats.gaps += 1
                    stats.gapSecondsPadded += delta
                    record(error: nil) { try writer.appendSilence(frames: Int(delta * Double(Self.outputRate))) }
                    writeLine(["event": "gap_padded", "seconds": round3(delta), "frame": writer.framesWritten, "host_ns": HostClock.nanos(chunk.hostTime)])
                } else {
                    flushConverter()
                    stats.longBreaks += 1
                    writeLine(["event": "long_break_not_padded", "seconds": round3(delta), "frame": writer.framesWritten, "host_ns": HostClock.nanos(chunk.hostTime)])
                }
                lastAnchorFrame = -Int64(Self.outputRate) // 中斷後立刻補一個錨點
            } else if abs(delta) > 0.02 {
                stats.discontinuities += 1
            }
        }
        expectedNextHost = chunk.hostTime &+ HostClock.host(nanos: UInt64(duration * 1e9))

        // 2. 錨點：至少每秒一筆「檔案第幾個樣本 ↔ 這個樣本的 host time」。
        if writer.framesWritten - lastAnchorFrame >= Int64(Self.outputRate) {
            writeLine(["frame": writer.framesWritten, "host_ns": HostClock.nanos(chunk.hostTime), "wall": Date().timeIntervalSince1970, "src_rate": chunk.sampleRate])
            lastAnchorFrame = writer.framesWritten
        }

        // 3. 音量（用原始取樣算）。
        var sq = 0.0; var pk: Float = 0
        for s in chunk.samples { sq += Double(s * s); pk = max(pk, abs(s)) }
        sumSquares += sq; sampleCount += Double(chunk.samples.count); peak = max(peak, pk)
        let rmsDB = Self.db(sqrt(sq / Double(chunk.samples.count)))
        if rmsDB > Self.silenceDBFS { soundSeconds += duration }
        lock.lock()
        live.levelDBFS = rmsDB; live.peakDBFS = Self.db(Double(pk)); live.lastChunkAt = Date()
        if rmsDB > Self.silenceDBFS { live.lastSoundAt = Date() }
        live.seconds = Double(writer.framesWritten) / Double(Self.outputRate)
        lock.unlock()

        // 4. 轉成 16 kHz 寫檔。
        if chunk.sampleRate != converterRate {
            if converterRate != 0 {
                flushConverter()
                stats.formatChanges += 1
                writeLine(["event": "sample_rate_changed", "from": converterRate, "to": chunk.sampleRate, "frame": writer.framesWritten, "host_ns": HostClock.nanos(chunk.hostTime)])
                lastAnchorFrame = -Int64(Self.outputRate)
            }
            converterRate = chunk.sampleRate
            if chunk.sampleRate == Double(Self.outputRate) {
                converter = nil
            } else {
                let inFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: chunk.sampleRate, channels: 1, interleaved: false)!
                converter = AVAudioConverter(from: inFormat, to: outFormat)
                converter?.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            }
        }
        let out: [Float]
        if let converter {
            out = convert(chunk.samples, with: converter, endOfStream: false)
        } else {
            out = chunk.samples
        }
        record(error: "寫檔失敗") { try writer.append(Self.toInt16(out)) }
    }

    private func convert(_ input: [Float], with converter: AVAudioConverter, endOfStream: Bool) -> [Float] {
        let inFormat = converter.inputFormat
        var pending: AVAudioPCMBuffer?
        if !input.isEmpty {
            guard let b = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: AVAudioFrameCount(input.count)) else { return [] }
            b.frameLength = AVAudioFrameCount(input.count)
            input.withUnsafeBufferPointer { b.floatChannelData![0].update(from: $0.baseAddress!, count: input.count) }
            pending = b
        }
        let capacity = AVAudioFrameCount(Double(input.count) * outFormat.sampleRate / inFormat.sampleRate) + 512
        var result = [Float]()
        while true {
            guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { break }
            var error: NSError?
            let status = converter.convert(to: outBuffer, error: &error) { _, inputStatus in
                if let p = pending { pending = nil; inputStatus.pointee = .haveData; return p }
                inputStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if outBuffer.frameLength > 0 {
                result += UnsafeBufferPointer(start: outBuffer.floatChannelData![0], count: Int(outBuffer.frameLength))
            }
            if status == .error { stats.errors.append("轉檔失敗：\(error?.localizedDescription ?? "未知")"); break }
            if status != .haveData || outBuffer.frameLength == 0 { break }
        }
        return result
    }

    private func flushConverter() {
        guard let converter else { return }
        let tail = convert([], with: converter, endOfStream: true)
        record(error: "寫檔失敗") { try writer.append(Self.toInt16(tail)) }
        converter.reset()
    }

    private func record(error prefix: String?, _ work: () throws -> Void) {
        do { try work() } catch {
            let message = "\(prefix ?? "錯誤")：\(error)"
            if stats.errors.count < 50, stats.errors.last != message { stats.errors.append(message) }
            lock.lock(); if fatal == nil { fatal = "\(error)" }; lock.unlock()
        }
    }

    private func writeLine(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        try? timeline.write(contentsOf: data + Data("\n".utf8))
    }

    private func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    static func toInt16(_ samples: [Float]) -> [Int16] {
        samples.map { Int16(max(-32768, min(32767, ($0 * 32767).rounded()))) }
    }

    static func db(_ amplitude: Double) -> Double { amplitude > 1e-6 ? max(-120, 20 * log10(amplitude)) : -120 }
}
