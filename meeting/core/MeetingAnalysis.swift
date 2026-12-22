import Foundation

/// 讀回一條聲音的時間軸，把「全系統時間」換成「這個檔案的第幾個樣本」。
/// 兩條聲音各自的取樣時鐘可能有微小飄移，這裡用相鄰錨點之間的實際斜率內插，飄移就被吸收掉。
struct MeetingTimeline {
    struct Anchor { let frame: Int64; let hostNanos: UInt64 }
    let anchors: [Anchor]
    let events: [[String: Any]]
    let sampleRate: Double

    init(url: URL, sampleRate: Double = Double(MeetingTrack.outputRate)) throws {
        self.sampleRate = sampleRate
        var anchors = [Anchor](), events = [[String: Any]]()
        let text = try String(contentsOf: url, encoding: .utf8)
        for line in text.split(separator: "\n") {
            // 最後一行可能因為當掉只寫了一半；讀不懂就跳過。
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            if obj["event"] != nil { events.append(obj); continue }
            if let f = (obj["frame"] as? NSNumber)?.int64Value, let h = (obj["host_ns"] as? NSNumber)?.uint64Value {
                anchors.append(Anchor(frame: f, hostNanos: h))
            }
        }
        self.anchors = anchors
        self.events = events
    }

    /// 某個全系統時間點落在這個檔案的第幾個樣本；超出範圍就用最近一段外插。
    func frame(atHostNanos t: UInt64) -> Double? {
        guard let first = anchors.first else { return nil }
        guard anchors.count > 1 else { return Double(first.frame) + Double(Int64(bitPattern: t &- first.hostNanos)) / 1e9 * sampleRate }
        var lo = 0
        while lo + 1 < anchors.count - 1 && anchors[lo + 1].hostNanos <= t { lo += 1 }
        let a = anchors[lo], b = anchors[lo + 1]
        let dt = Double(Int64(bitPattern: b.hostNanos &- a.hostNanos))
        let rate = dt > 0 ? Double(b.frame - a.frame) / (dt / 1e9) : sampleRate
        // 錨點之間若有長中斷（不補靜音），斜率會很小；這時用標準取樣率。
        let useRate = (rate > sampleRate * 0.9 && rate < sampleRate * 1.1) ? rate : sampleRate
        return Double(a.frame) + Double(Int64(bitPattern: t &- a.hostNanos)) / 1e9 * useRate
    }

    /// 這個檔案的第幾個樣本對應的全系統時間。
    func hostNanos(atFrame f: Int64) -> UInt64? {
        guard let first = anchors.first else { return nil }
        var a = first
        for anchor in anchors where anchor.frame <= f { a = anchor }
        let seconds = Double(f - a.frame) / sampleRate
        return UInt64(max(0, Double(a.hostNanos) + seconds * 1e9))
    }
}

/// 沒戴耳機時，麥克風也會收到喇叭放出來的對方聲音。用兩條的音量起伏做相關，估計重複的程度與延遲。
/// 結果只是判斷依據，不改動錄音。
enum MeetingEchoEstimate {
    struct Result: Codable { let correlation: Double; let lagMilliseconds: Int; let framesCompared: Int; let likelyDuplicated: Bool; let note: String }

    static func envelope(_ samples: [Int16], sampleRate: Int, windowMs: Int = 20) -> [Double] {
        let w = max(1, sampleRate * windowMs / 1000)
        var out = [Double](); out.reserveCapacity(samples.count / w + 1)
        var i = 0
        while i + w <= samples.count {
            var s = 0.0
            for j in i..<(i + w) { let v = Double(samples[j]) / 32768; s += v * v }
            out.append(sqrt(s / Double(w)))
            i += w
        }
        return out
    }

    /// micOffsetFrames：電腦聲音檔的第 0 個樣本，在麥克風檔裡是第幾個樣本（由時間軸換算）。
    static func estimate(mic: [Int16], system: [Int16], sampleRate: Int, micOffsetFrames: Int, maxLagMs: Int = 300) -> Result {
        let windowMs = 20
        let w = sampleRate * windowMs / 1000
        let micEnv = envelope(mic, sampleRate: sampleRate, windowMs: windowMs)
        let sysEnv = envelope(system, sampleRate: sampleRate, windowMs: windowMs)
        let base = micOffsetFrames / max(1, w)
        let maxLag = maxLagMs / windowMs
        let sysActive = sysEnv.map { $0 > 0.003 } // 約 -50 dBFS
        var best = (corr: 0.0, lag: 0, n: 0)
        for lag in 0...maxLag {
            var xs = [Double](), ys = [Double]()
            for (k, s) in sysEnv.enumerated() where sysActive[k] {
                let m = k + base + lag
                guard m >= 0, m < micEnv.count else { continue }
                xs.append(log10(s + 1e-5)); ys.append(log10(micEnv[m] + 1e-5))
            }
            guard xs.count >= 25 else { continue }
            let c = pearson(xs, ys)
            if c > best.corr { best = (c, lag, xs.count) }
        }
        let likely = best.corr > 0.5
        let note: String
        if best.n == 0 { note = "電腦聲音幾乎沒有內容，無法判斷" }
        else if likely { note = "麥克風裡很可能也錄到喇叭播出的對方聲音（延遲約 \(best.lag * windowMs) 毫秒）" }
        else { note = "麥克風裡看不出喇叭聲音的明顯重複" }
        return Result(correlation: (best.corr * 1000).rounded() / 1000, lagMilliseconds: best.lag * windowMs,
                      framesCompared: best.n, likelyDuplicated: likely, note: note)
    }

    static func pearson(_ x: [Double], _ y: [Double]) -> Double {
        let n = Double(x.count)
        let mx = x.reduce(0, +) / n, my = y.reduce(0, +) / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for i in 0..<x.count { let a = x[i] - mx, b = y[i] - my; sxy += a * b; sxx += a * a; syy += b * b }
        return sxx > 0 && syy > 0 ? sxy / sqrt(sxx * syy) : 0
    }
}

/// App 當掉或被強制結束後，把資料夾裡的錄音補正成可讀，並在 session.json 標記「已救回」。
enum MeetingRecovery {
    struct Report: Codable { let directory: String; let files: [String: Double]; let repaired: [String]; let sessionWasFinished: Bool }

    static func recover(_ directory: URL) throws -> Report {
        var files = [String: Double](), repaired = [String]()
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".wav") }.sorted()
        for name in names {
            let url = directory.appendingPathComponent(name)
            let r = try MeetingWAVFile.repair(url)
            let rate = try MeetingWAVFile.info(url).sampleRate
            files[name] = Double(r.frames) / Double(max(1, rate))
            if r.repaired { repaired.append(name) }
        }
        let sessionURL = directory.appendingPathComponent("session.json")
        var finished = false
        if let data = try? Data(contentsOf: sessionURL), var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            finished = (obj["state"] as? String) == "finished"
            if !finished {
                obj["state"] = "recovered_after_crash"
                obj["recovered_at"] = ISO8601DateFormatter().string(from: Date())
                obj["recovered_seconds"] = files
                if let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) { try? out.write(to: sessionURL, options: .atomic) }
            }
        }
        return Report(directory: directory.path, files: files, repaired: repaired, sessionWasFinished: finished)
    }

    /// 找出上次沒有正常結束的錄音資料夾。
    static func unfinishedSessions(in base: URL) -> [URL] {
        guard let dirs = try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        return dirs.filter { dir in
            guard let data = try? Data(contentsOf: dir.appendingPathComponent("session.json")),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
            return (obj["state"] as? String) == "recording"
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}
