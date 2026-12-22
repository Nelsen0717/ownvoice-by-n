import Foundation

/// 邊錄邊落地的 16-bit PCM 單聲道 WAV。
///
/// 每次 append 直接 write(2) 進檔案（資料進了核心的檔案快取，App 當掉或被強制結束也不會丟）；
/// 標頭裡的長度每隔一段時間補寫一次。最後一次補寫之後才寫入的樣本，標頭不知道，
/// 讀檔前用 `MeetingWAVFile.repair` 依實際檔案大小把標頭補正即可讀回。
/// 斷電或核心當機只保證最後一次 fsync 之前的內容。
final class MeetingWAVWriter {
    static let headerSize = 44
    let url: URL
    let sampleRate: Int
    private var fd: Int32
    private(set) var framesWritten: Int64 = 0
    private var lastHeaderUpdate = Date()
    private var lastSync = Date()
    var headerInterval: TimeInterval = 2
    var syncInterval: TimeInterval = 10

    init(url: URL, sampleRate: Int) throws {
        self.url = url
        self.sampleRate = sampleRate
        // O_EXCL：檔案已經存在就失敗，任何情況都不截斷已有的錄音。
        fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else {
            let reason = errno == EEXIST ? "檔案已經存在，不覆蓋" : String(cString: strerror(errno))
            throw MeetingAudioError.file("無法建立 \(url.lastPathComponent)（\(reason)）")
        }
        var header = MeetingWAVFile.header(sampleRate: sampleRate, dataBytes: 0)
        guard header.withUnsafeMutableBytes({ write(fd, $0.baseAddress, $0.count) }) == Self.headerSize else {
            Darwin.close(fd); throw MeetingAudioError.file("無法寫入 \(url.lastPathComponent) 標頭")
        }
    }

    deinit { if fd >= 0 { Darwin.close(fd) } }

    func append(_ samples: [Int16]) throws {
        guard !samples.isEmpty else { return }
        guard fd >= 0 else { throw MeetingAudioError.file("\(url.lastPathComponent) 已關閉") }
        let expected = samples.count * 2
        let written = samples.withUnsafeBytes { raw -> Int in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n < 0 { if errno == EINTR { continue }; return -1 }
                offset += n
            }
            return offset
        }
        guard written == expected else { throw MeetingAudioError.file("寫入 \(url.lastPathComponent) 失敗（\(String(cString: strerror(errno)))，磁碟可能滿了）") }
        framesWritten += Int64(samples.count)
        let now = Date()
        if now.timeIntervalSince(lastHeaderUpdate) >= headerInterval { updateHeader(); lastHeaderUpdate = now }
        if now.timeIntervalSince(lastSync) >= syncInterval { fsync(fd); lastSync = now }
    }

    func appendSilence(frames: Int) throws {
        var remaining = frames
        let block = [Int16](repeating: 0, count: 16_000)
        while remaining > 0 {
            let n = min(remaining, block.count)
            try append(Array(block[0..<n]))
            remaining -= n
        }
    }

    func updateHeader() {
        guard fd >= 0 else { return }
        var header = MeetingWAVFile.header(sampleRate: sampleRate, dataBytes: framesWritten * 2)
        _ = header.withUnsafeMutableBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
    }

    func close() {
        guard fd >= 0 else { return }
        updateHeader()
        fsync(fd)
        Darwin.close(fd)
        fd = -1
    }

    /// 只給自測用：模擬當掉——不補標頭、不 fsync 就放手。
    func abandonForTesting() { if fd >= 0 { Darwin.close(fd); fd = -1 } }
}

enum MeetingWAVFile {
    static func header(sampleRate: Int, dataBytes: Int64) -> [UInt8] {
        let data = UInt32(clamping: dataBytes)
        var h = [UInt8]()
        func u32(_ v: UInt32) { h += withUnsafeBytes(of: v.littleEndian, Array.init) }
        func u16(_ v: UInt16) { h += withUnsafeBytes(of: v.littleEndian, Array.init) }
        h += Array("RIFF".utf8); u32(36 &+ data); h += Array("WAVE".utf8)
        h += Array("fmt ".utf8); u32(16); u16(1); u16(1)
        u32(UInt32(sampleRate)); u32(UInt32(sampleRate * 2)); u16(2); u16(16)
        h += Array("data".utf8); u32(data)
        return h
    }

    struct Info { let sampleRate: Int; let headerFrames: Int64; let actualFrames: Int64 }

    static func info(_ url: URL) throws -> Info {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: MeetingWAVWriter.headerSize) ?? Data()
        guard head.count == MeetingWAVWriter.headerSize, head.prefix(4) == Data("RIFF".utf8),
              head[8..<12] == Data("WAVE".utf8), head[36..<40] == Data("data".utf8) else {
            throw MeetingAudioError.file("\(url.lastPathComponent) 不是這個錄音器寫的 WAV")
        }
        func u32(_ at: Int) -> UInt32 { head[at..<at + 4].enumerated().reduce(0) { $0 | UInt32($1.element) << (8 * $1.offset) } }
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 ?? 0
        return Info(sampleRate: Int(u32(24)), headerFrames: Int64(u32(40)) / 2,
                    actualFrames: max(0, size - Int64(MeetingWAVWriter.headerSize)) / 2)
    }

    /// 當掉後讀回：標頭的長度跟檔案實際長度不一致就補正（尾端若有半個樣本就截掉）。
    /// 回傳補正後可讀的樣本數，以及這次有沒有真的改動。
    @discardableResult
    static func repair(_ url: URL) throws -> (frames: Int64, repaired: Bool) {
        let i = try info(url)
        let size = Int64(MeetingWAVWriter.headerSize) + i.actualFrames * 2
        let current = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64 ?? 0
        guard i.headerFrames != i.actualFrames || current != size else { return (i.actualFrames, false) }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        if current != size { try handle.truncate(atOffset: UInt64(size)) }
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(header(sampleRate: i.sampleRate, dataBytes: i.actualFrames * 2)))
        try handle.synchronize()
        return (i.actualFrames, true)
    }

    /// 只讀前 maxFrames 個樣本（兩小時的檔不必整個讀進記憶體）。
    static func readSamples(_ url: URL, maxFrames: Int = .max) throws -> (samples: [Int16], sampleRate: Int) {
        let i = try info(url)
        let count = Int(min(i.actualFrames, Int64(maxFrames)))
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(MeetingWAVWriter.headerSize))
        let body = try handle.read(upToCount: count * 2) ?? Data()
        var samples = [Int16](repeating: 0, count: body.count / 2)
        _ = samples.withUnsafeMutableBytes { body.copyBytes(to: $0) }
        return (samples.map { Int16(littleEndian: $0) }, i.sampleRate)
    }
}

enum MeetingAudioError: Error, CustomStringConvertible {
    case file(String)
    case coreAudio(String, OSStatus)
    case permission(String)
    case other(String)

    var description: String {
        switch self {
        case .file(let s), .permission(let s), .other(let s): return s
        case .coreAudio(let s, let status): return "\(s)（錯誤碼 \(status)\(MeetingAudioError.fourCC(status))）"
        }
    }

    static func fourCC(_ status: OSStatus) -> String {
        let bytes = withUnsafeBytes(of: UInt32(bitPattern: status).bigEndian, Array.init)
        guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return "" }
        return " '" + String(decoding: bytes, as: UTF8.self) + "'"
    }
}
