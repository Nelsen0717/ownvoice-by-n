import AVFoundation
import SwiftUI

// 記錄頁的播放：麥克風與電腦聲音兩條一起播、可以跳到任一秒；播到哪一句、時間帶上誰在講，都從這裡算。
// 時間一律是「會議時間」（transcript.json 的 segments 用的那條）；某條錄音檔的時間＝會議時間－那條的 offset。

enum RecordTimeline {
    /// 會議時間 t 對到某條錄音檔：從檔案的第幾秒開始放、要等多久才開始（這條比會議晚開始錄）。
    static func fileTime(meeting t: Double, offset: Double) -> (file: Double, delay: Double) {
        t >= offset ? (t - offset, 0) : (0, offset - t)
    }

    /// 播到 t 時要標示哪一句：開始時間不晚於 t 的最後一句，而且還在講（或剛講完不到 grace 秒）。沒有就 nil。
    static func lineIndex(at t: Double, starts: [Double], ends: [Double], grace: Double = 1.5) -> Int? {
        guard !starts.isEmpty else { return nil }
        var lo = 0, hi = starts.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0 else { return nil }
        return t < ends[found] + grace ? found : nil
    }

    struct Band: Equatable {
        let start: Double
        let end: Double
        let speaker: String
    }

    /// 時間帶：同一位連續講（中間停不到 gap 秒）併成一段；沒有分人的句子不畫。
    static func bands(_ lines: [(start: Double, end: Double, speaker: String?)], gap: Double = 1.5) -> [Band] {
        var out: [Band] = []
        for line in lines.sorted(by: { $0.start < $1.start }) {
            guard let who = line.speaker, line.end > line.start else { continue }
            if let last = out.last, last.speaker == who, line.start - last.end <= gap {
                out[out.count - 1] = Band(start: last.start, end: max(last.end, line.end), speaker: who)
            } else {
                out.append(Band(start: line.start, end: line.end, speaker: who))
            }
        }
        return out
    }

    /// 畫在螢幕上用的時間帶：把帶子切成 minWidth（點）寬的小格，由左往右一格一格決定給誰。
    /// 每個人記一個差額：「到這一格為止實際講了多久」減「到目前為止帶子上已經給他多寬（換成秒）」；
    /// 這一格從「這一格裡有講話的人」當中，給差額最大的那位。所以局部只會出現那一格真的有講話的人，
    /// 整條帶子各顏色的寬度比例又會貼近實際占比（兩人快速來回也不會被講比較多的人吃掉整條）。
    /// 一格裡講話不到一半就留空（真的安靜的地方還是空的）；相鄰同一人的格子再併起來，每段至少約 4 點寬。
    static func screenBands(_ bands: [Band], duration: Double, width: Double, minWidth: Double = 4) -> [Band] {
        guard duration > 0, width > 0, minWidth > 0 else { return bands }
        let count = max(1, Int((width / minWidth).rounded(.down)))
        let cell = duration / Double(count)
        var time = [[String: Double]](repeating: [:], count: count)
        for band in bands {
            let first = max(0, min(count - 1, Int(band.start / cell)))
            let last = max(0, min(count - 1, Int(band.end / cell)))
            guard first <= last else { continue }
            for i in first...last {
                let overlap = min(band.end, Double(i + 1) * cell) - max(band.start, Double(i) * cell)
                if overlap > 0 { time[i][band.speaker, default: 0] += overlap }
            }
        }
        // 有上色的格子（講話至少半格）；每給一格算他拿走「平均一格的講話量」，整條加起來剛好等於上色格子裡的講話總量
        let totals = time.map { $0.values.reduce(0, +) }
        let colored = totals.filter { $0 >= cell / 2 }
        guard !colored.isEmpty else { return [] }
        let share = colored.reduce(0, +) / Double(colored.count)
        var owed: [String: Double] = [:]      // 實際講的 − 已經給的寬度（秒）
        var out: [Band] = []
        for i in 0..<count {
            for (who, t) in time[i] { owed[who, default: 0] += t }
            guard totals[i] >= cell / 2,
                  let who = time[i].keys.max(by: { a, b in
                      let x = owed[a] ?? 0, y = owed[b] ?? 0
                      return x != y ? x < y : a > b
                  }) else { continue }
            owed[who, default: 0] -= share
            let start = Double(i) * cell, end = Double(i + 1) * cell
            if let last = out.last, last.speaker == who, abs(last.end - start) < cell / 1000 {
                out[out.count - 1] = Band(start: last.start, end: end, speaker: who)
            } else {
                out.append(Band(start: start, end: end, speaker: who))
            }
        }
        return out
    }

    /// 點或拖曳在寬 width 的帶子上 x 的位置 → 會議時間。
    static func time(x: Double, width: Double, duration: Double) -> Double {
        guard width > 0, duration > 0 else { return 0 }
        return min(max(0, x / width), 1) * duration
    }
}

/// 一個顏色的 sRGB（0–1）。
struct RGB: Equatable {
    let r: Double, g: Double, b: Double
    init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }
    var color: Color { Color(red: r, green: g, blue: b) }
    /// 往白色調淡（同一個顏色第二個人用）。
    func lifted(_ amount: Double) -> RGB { RGB(r + (1 - r) * amount, g + (1 - g) * amount, b + (1 - b) * amount) }

    /// WCAG 相對亮度與對白底的對比。
    var luminance: Double {
        func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
    var contrastOnWhite: Double { 1.05 / (luminance + 0.05) }
}

/// 一位說話者的顏色：色塊（時間帶、圖例、圓點）與文字（名字，同色相加深到對白底 4.5 以上）分開。
struct SpeakerColor: Equatable {
    let swatch: RGB
    let text: RGB
    var fill: Color { swatch.color }
    var ink: Color { text.color }
}

/// 說話者的顏色：自己永遠用深綠；其他人用六個低彩度、紅綠色弱下也分得開（明度錯開）的顏色。
/// 顏色跟著人走，而且不存任何東西：用名字（去掉前後空白、不分大小寫）算一個穩定的雜湊對到六色之一，
/// 所以同一個名字每一場都是同一個顏色（手動取名的場次和被聲音認出的場次一樣）；改名之後顏色跟著新名字。同一場兩個人算到同一色：講話比例高的先拿，後面的挪到下一個沒人用的顏色；
/// 還沒有名字的「說話者 N」依編號拿這一場剩下的顏色；超過六位才用同色調淡一階。
enum SpeakerPalette {
    static let me = SpeakerColor(swatch: RGB(0.12, 0.40, 0.31), text: RGB(0.12, 0.40, 0.31))
    static let slots: [SpeakerColor] = [
        SpeakerColor(swatch: RGB(0.492, 0.675, 0.873), text: RGB(0.295, 0.471, 0.656)),   // 藍
        SpeakerColor(swatch: RGB(0.790, 0.546, 0.400), text: RGB(0.632, 0.399, 0.257)),   // 陶土
        SpeakerColor(swatch: RGB(0.531, 0.367, 0.095), text: RGB(0.531, 0.367, 0.095)),   // 赭黃
        SpeakerColor(swatch: RGB(0.378, 0.275, 0.440), text: RGB(0.378, 0.275, 0.440)),   // 梅紫
        SpeakerColor(swatch: RGB(0.413, 0.471, 0.504), text: RGB(0.407, 0.466, 0.498)),   // 石板
        SpeakerColor(swatch: RGB(0.870, 0.593, 0.658), text: RGB(0.638, 0.381, 0.446)),   // 玫瑰
    ]

    /// 開發期間的版本曾把「名字 → 顏色」存在偏好設定；現在不存了，App 啟動時把留下來的刪掉。
    static let legacyDefaultsKey = "meetingSpeakerColorSlots"
    static func removeLegacyStorage(_ defaults: UserDefaults) {
        if defaults.object(forKey: legacyDefaultsKey) != nil { defaults.removeObject(forKey: legacyDefaultsKey) }
    }

    /// 第 round 輪（同一場第二個用到這個顏色的人）：色塊調淡，文字不變。
    static func color(slot: Int, round: Int) -> SpeakerColor {
        let base = slots[((slot % slots.count) + slots.count) % slots.count]
        guard round > 0 else { return base }
        return SpeakerColor(swatch: base.swatch.lifted(min(0.6, 0.35 * Double(round))), text: base.text)
    }

    /// 這個人本來的顏色（還沒考慮同場撞色）：FNV-1a 雜湊，跟 Swift 內建的 hashValue 不同，每次開 App 都一樣。
    static func preferredSlot(for key: String) -> Int {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return Int(hash % UInt64(slots.count))
    }

    /// 算顏色用的鍵：一律用名字（不分大小寫、去掉前後空白）；還沒有名字的是 nil。
    static func key(_ sp: MeetingSpeaker) -> String? {
        guard let name = sp.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty else { return nil }
        return "name:" + name.lowercased()
    }

    /// 一場裡每位說話者的顏色（id → 顏色）；名字對應也一起給（待辦負責人只有名字）。
    static func map(_ speakers: [MeetingSpeaker]) -> (byId: [String: SpeakerColor], byName: [String: SpeakerColor]) {
        var byId: [String: SpeakerColor] = [:], byName: [String: SpeakerColor] = [:]
        var used: [Int: Int] = [:]          // 顏色 → 這一場已經幾個人用
        func take(_ slot: Int) -> SpeakerColor {
            let round = used[slot, default: 0]
            used[slot] = round + 1
            return color(slot: slot, round: round)
        }
        /// 從 start 開始依序找第一個這一場沒人用的顏色；都用過了就挑用得最少的（從 start 起算的順序決勝）。
        func free(from start: Int) -> Int {
            let order = (0..<slots.count).map { (start + $0) % slots.count }
            return order.first { used[$0, default: 0] == 0 } ?? order.min { used[$0, default: 0] < used[$1, default: 0] } ?? start
        }
        let others = speakers.filter { !$0.isMe }
        // 有名字或代號的先拿：講話比例高的先，比例一樣看 id
        let known = others.compactMap { sp in key(sp).map { (sp, $0) } }
            .sorted { $0.0.share != $1.0.share ? $0.0.share > $1.0.share : $0.0.id < $1.0.id }
        for (sp, k) in known { byId[sp.id] = take(free(from: preferredSlot(for: k))) }
        // 還沒有名字的：依編號拿剩下的顏色
        let unnamed = others.filter { key($0) == nil }
            .sorted { $0.display.localizedStandardCompare($1.display) == .orderedAscending }
        for sp in unnamed { byId[sp.id] = take(free(from: 0)) }
        for sp in speakers where sp.isMe { byId[sp.id] = me }
        for sp in speakers { if let c = byId[sp.id], byName[sp.display] == nil { byName[sp.display] = c } }
        return (byId, byName)
    }
}

/// 現在播到哪一句：只有句子換了才通知（逐字稿只看這個，不看每 0.1 秒的時間）。
@MainActor
final class PlaybackCursor: ObservableObject {
    @Published private(set) var line: Int?
    private(set) var changes = 0
    private let starts: [Double]
    private let ends: [Double]

    init(starts: [Double], ends: [Double]) { self.starts = starts; self.ends = ends }

    func update(_ t: Double) {
        let next = RecordTimeline.lineIndex(at: t, starts: starts, ends: ends)
        if next != line { line = next; changes += 1 }
    }
    func clear() { if line != nil { line = nil; changes += 1 } }
}

@MainActor
final class MeetingPlayer: ObservableObject {
    @Published private(set) var position: Double = 0
    @Published private(set) var playing = false
    let duration: Double
    /// 播到哪一句（給逐字稿）；記錄頁本體不看 position，只有游標、時間數字看。
    let cursor: PlaybackCursor
    private var players: [(player: AVAudioPlayer, offset: Double)] = []
    private var startedAt: (device: TimeInterval, position: Double)?
    private var timer: Timer?

    /// tracks：有的錄音檔與它的 offset；讀不開的略過（只有一條也能播）。
    init(tracks: [(url: URL, offset: Double)], duration: Double, starts: [Double] = [], ends: [Double] = []) {
        cursor = PlaybackCursor(starts: starts, ends: ends)
        for t in tracks {
            if let p = try? AVAudioPlayer(contentsOf: t.url) { p.prepareToPlay(); players.append((p, t.offset)) }
        }
        let audioEnd = players.map { $0.offset + $0.player.duration }.max() ?? 0
        self.duration = max(duration, 0) > 0 ? duration : audioEnd
    }

    var hasAudio: Bool { !players.isEmpty }
    /// 錄音檔實際能放到哪（長會議的合成場次錄音比會議短）。
    var audioEnd: Double { players.map { $0.offset + $0.player.duration }.max() ?? 0 }

    func toggle() { playing ? pause() : play(from: position >= min(duration, audioEnd) - 0.05 ? 0 : position) }

    /// 從會議時間 t 開始放（兩條一起、對齊）。
    func play(from t: Double) {
        guard hasAudio else { return }
        stopPlayers()
        let start = min(max(0, t), duration)
        position = start
        cursor.update(start)
        guard let reference = players.first?.player.deviceCurrentTime else { playing = false; return }
        let lead = 0.06   // 兩條用同一個起點，留一點時間準備
        var any = false
        for (player, offset) in players {
            let (file, delay) = RecordTimeline.fileTime(meeting: start, offset: offset)
            guard file < player.duration else { continue }
            player.currentTime = file
            any = player.play(atTime: reference + lead + delay) || any
        }
        guard any else {
            // 跳到錄音檔之外（錄音比逐字稿短）：停在那裡，不要卡在「播放中」
            stopPlayers(); playing = false
            return
        }
        startedAt = (reference + lead, start)
        playing = true
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// 跳到 t：在播就從那裡接著播；停著就只移過去。
    func seek(to t: Double, play shouldPlay: Bool = true) {
        if shouldPlay || playing { play(from: t) } else { position = min(max(0, t), duration); cursor.update(position) }
    }

    func pause() {
        if playing { tick() }
        stopPlayers()
        playing = false
    }

    /// 離開頁面：停掉、不留計時器。
    func stop() { pause() }

    private func tick() {
        guard playing, let startedAt, let device = players.first?.player.deviceCurrentTime else { return }
        position = min(duration, startedAt.position + max(0, device - startedAt.device))
        cursor.update(position)
        if position >= min(duration, audioEnd) - 0.02 || !players.contains(where: { $0.player.isPlaying }) && device > startedAt.device + 0.3 {
            stopPlayers(); playing = false
        }
    }

    private func stopPlayers() {
        timer?.invalidate(); timer = nil
        for (player, _) in players { player.stop() }
        startedAt = nil
    }
}
