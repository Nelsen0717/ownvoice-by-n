import Foundation

// 會議中面板的資料層：畫面只跟 MeetingLiveStore 講話。
// 使用者的動作（標題、隨手記、在場的人、點名、復原）走 MeetingLiveSource：App 裡是 CommandMeetingLiveSource，
// 一個動作一個 meeting_names.py 的 live-* 指令（docs/MEETING.md 第 5 節）；測試與出圖用放在記憶體裡的 MemoryMeetingLiveSource。
// 逐字（剛剛講到）由 MeetingLiveScheduler 從 meeting_live_step 拿來，丟給 MeetingLiveStore.receive。
// 這一版沒有即時小結、不靠聲音認人：在場的只有自己、會議 App 名單（用問的）、手動加的、點名的。
// 畫面這一側不寫任何場次檔：會改資料的一律交給來源。

// MARK: - 資料

struct LiveTitle: Equatable {
    var text: String
    /// "user"：使用者改過；"default"：預設的「會議 14:30」。
    var source: String
    var isDefault: Bool { source != "user" }
}

struct LiveNote: Identifiable, Equatable {
    var id: String
    /// 牆上時間「14:31」（取開始打字那一刻）。
    var wall: String
    var text: String
}

struct LivePerson: Identifiable, Equatable {
    /// present：在場；suggested：會議 App 名單上的，還沒問過。
    enum State: String { case present, suggested }
    /// me：自己；app：會議 App 與會名單；user：使用者自己加的（含點名時打的新名字）。
    enum Source: String { case me, app, user }
    var id: String
    var name: String
    var state: State
    var source: Source
    var isMe: Bool { source == .me }
}

struct LiveMark: Identifiable, Equatable {
    var id: String
    var wall: String
    var who: String
}

/// 「剛剛講到」的一句逐字；skipped 是「這段沒跟上，結束後補」那種占位行。
struct LiveLine: Identifiable, Equatable {
    var id: String
    var wallFrom: String
    var text: String
    var skipped = false
}

/// 最下面還沒定案的那一句。
struct LiveNow: Equatable {
    var stem: String
    var wall: String
    var text: String
}

enum LiveMode: String { case normal, behind, paused, off }

/// 下一次「復原」會退回什麼。
struct LiveUndo: Equatable {
    var kind: String
    var text: String
}

struct LiveSnapshot: Equatable {
    var title: LiveTitle
    var notes: [LiveNote] = []
    var people: [LivePerson] = []
    /// 按過「不是」的名字（會議 App 名單上的人不再問）。
    var absent: [String] = []
    var marks: [LiveMark] = []
    var lines: [LiveLine] = []
    var now: LiveNow? = nil
    var mode: LiveMode = .normal
    /// 面板那行小字（引擎頂層的 note、暫停、停下的原因）；nil 就用預設的那句。
    var note: String? = nil
    var undo: LiveUndo? = nil

    static func defaultTitle(startedAt: Date) -> LiveTitle {
        LiveTitle(text: "會議 " + LiveClock.wall(startedAt), source: "default")
    }
    static let me = LivePerson(id: "me", name: "我", state: .present, source: .me)
}

struct LiveError: Error, Equatable {
    let message: String
}

// MARK: - 讀引擎的 JSON

enum LiveJSON {
    /// 「14:31:05」→「14:31」。
    static func hm(_ clock: Any?) -> String {
        guard let c = clock as? String else { return "" }
        return String(c.prefix(5))
    }
    static func title(_ obj: Any?, fallback: LiveTitle) -> LiveTitle {
        guard let d = obj as? [String: Any], let text = d["text"] as? String, !text.isEmpty else { return fallback }
        return LiveTitle(text: text, source: (d["source"] as? String) ?? "user")
    }
    static func note(_ d: [String: Any]) -> LiveNote? {
        guard let id = d["id"] as? String, let text = d["text"] as? String else { return nil }
        return LiveNote(id: id, wall: hm(d["clock"]), text: text)
    }
    static func mark(_ d: [String: Any]) -> LiveMark? {
        guard let id = d["id"] as? String, let who = d["who"] as? String else { return nil }
        return LiveMark(id: id, wall: hm(d["clock"]), who: who)
    }
    static func now(_ obj: Any?) -> LiveNow? {
        guard let d = obj as? [String: Any], let text = d["text"] as? String, !text.isEmpty else { return nil }
        return LiveNow(stem: (d["stem"] as? String) ?? "", wall: hm(d["wall"]), text: text)
    }
    static func list<T>(_ obj: Any?, _ f: ([String: Any]) -> T?) -> [T] {
        ((obj as? [[String: Any]]) ?? []).compactMap(f)
    }

    /// live-state 的回傳 → 快照（逐字、模式不在裡面，由排程器另外給）。
    static func snapshot(_ json: [String: Any], startedAt: Date) -> LiveSnapshot {
        var s = LiveSnapshot(title: title(json["title"], fallback: LiveSnapshot.defaultTitle(startedAt: startedAt)))
        s.notes = list(json["notes"], note)
        s.marks = list(json["marks"], mark)
        s.people = [LiveSnapshot.me]
        for d in (json["people"] as? [[String: Any]]) ?? [] {
            guard let name = d["name"] as? String else { continue }
            let source: LivePerson.Source = (d["source"] as? String) == "app" ? .app : .user
            if (d["state"] as? String) == "not_present" { s.absent.append(name); continue }
            s.people.append(LivePerson(id: (d["id"] as? String) ?? "\(source.rawValue):\(name)", name: name, state: .present, source: source))
        }
        if let u = json["undo"] as? [String: Any], let kind = u["kind"] as? String {
            s.undo = LiveUndo(kind: kind, text: (u["text"] as? String) ?? "")
        }
        return s
    }
}

enum LiveClock {
    /// 「14:31」：面板上的時間一律是牆上時間。
    static func wall(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hant_TW")
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }
    /// 跟錄音核心時間軸同一個時鐘（timeline.jsonl 的 host_ns）。
    static func hostNanos() -> UInt64 { HostClock.nanos(HostClock.now()) }
    /// 「這一刻」：給 live-note、live-mark 的 --host-ns 與 --wall（牆上時間的秒數）。
    struct Moment: Equatable {
        var hostNs: UInt64
        var wall: Double
        var display: String { LiveClock.wall(Date(timeIntervalSince1970: wall)) }
    }
    static func moment() -> Moment { Moment(hostNs: hostNanos(), wall: Date().timeIntervalSince1970) }
}

// MARK: - 剛剛講到：兩條聲音併成一份、切成句子

/// 定案的逐字一塊最長約 30 秒；面板一句一句顯示。電腦聲音與麥克風錄到同一段話（回音）時只顯示一次。
struct LiveTranscriptFold {
    var keep = 40
    /// 兩塊的錄音時間要重疊到什麼程度才算「同一段」：容許幾秒誤差（兩條聲音的檔案開始時間差一點點）。
    var overlapSlack: Double = 3
    private(set) var lines: [LiveLine] = []
    private var recent: [Heard] = []
    private var seen = Set<Int>()

    /// 最近聽到的一句（或一整塊，whole）：哪一條聲音、錄音時間、正規化後的字。
    private struct Heard { let stem: String; let start: Double; let end: Double; let norm: String; let whole: Bool }

    /// 「HH:MM:SS」→ 一天裡的第幾秒。
    static func seconds(_ wall: String) -> Double? {
        let p = wall.split(separator: ":").compactMap { Double($0) }
        guard p.count >= 2 else { return nil }
        return p[0] * 3600 + p[1] * 60 + (p.count > 2 ? p[2] : 0)
    }

    static func sentences(_ text: String) -> [String] {
        var out: [String] = [], cur = ""
        for ch in text {
            cur.append(ch)
            if "。！？!?；;\n".contains(ch) {
                let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { out.append(t) }
                cur = ""
            }
        }
        let t = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { out.append(t) }
        return out
    }

    static func normalize(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(Character.init))
    }

    /// 改一個字意思就不一樣的字：數字、日期與星期、否定。兩句在這些字上不一樣，就一定不是同一句。
    /// 月初／月底、上旬／下旬（初、底、旬）。「中」不放：「會議中／會議」這種真回音會被當成兩句；「月中」「中旬」放在下面的詞表。
    static let meaningful: Set<Character> = Set("0123456789０１２３４５６７８９零〇一二兩三四五六七八九十百千萬億半日天週周星期禮拜月年號今明昨後前上下早晚午點分秒不沒別未非否無初底旬")
    /// 有意義的詞（數出現幾次來比）：月中、中旬，英文的星期與月份（正規化後沒有空白）。
    static let meaningfulWords = ["月中", "中旬",
                                  "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
                                  "january", "february", "march", "april", "may", "june", "july", "august",
                                  "september", "october", "november", "december", "today", "tomorrow", "yesterday", "not"]
    static func wordCounts(_ s: String) -> [Int] {
        meaningfulWords.map { s.components(separatedBy: $0).count - 1 }
    }

    /// 兩句是不是同一句（喇叭的聲音被麥克風收進去，兩邊各辨識一次，字會有一兩個不同）。
    /// 寧可重複顯示，也不要藏掉一句真的話：短句只有完全相同才算；長句（正規化後 8 個字以上）片段相似度 0.8 以上，
    /// 而且數字、日期、星期、否定字完全一樣才算；一句包含另一句不算。
    static func same(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        if a.filter(meaningful.contains) != b.filter(meaningful.contains) { return false }
        if wordCounts(a) != wordCounts(b) { return false }
        guard min(a.count, b.count) >= 8 else { return false }
        func grams(_ s: String) -> [String: Int] {
            let c = Array(s); var g: [String: Int] = [:]
            for i in 0..<(c.count - 1) { g[String(c[i...i + 1]), default: 0] += 1 }
            return g
        }
        let ga = grams(a), gb = grams(b)
        let common = ga.reduce(0) { $0 + min($1.value, gb[$1.key] ?? 0) }
        let total = ga.values.reduce(0, +) + gb.values.reduce(0, +)
        return total > 0 && Double(2 * common) / Double(total) >= 0.8
    }

    /// 正規化後不到 8 個字的是短句（「好」「對」「嗯」「好的」「好我來處理」）。
    static func short(_ norm: String) -> Bool { norm.count < 8 }

    private func overlaps(_ h: Heard, _ stem: String, _ start: Double, _ end: Double) -> Bool {
        h.stem != stem && h.start <= end + overlapSlack && start <= h.end + overlapSlack
    }

    /// 這一句對得到另一條聲音在重疊時間內的某一句（回音）。
    /// 短句只跟另一條「完全相同的獨立一句」比：另一條只是在長句或整塊裡剛好含這幾個字，不算。
    private func echo(_ stem: String, _ start: Double, _ end: Double, _ norm: String) -> Bool {
        recent.contains {
            overlaps($0, stem, start, end) && (Self.short(norm) ? (!$0.whole && $0.norm == norm) : Self.same($0.norm, norm))
        }
    }

    /// 整塊已經對上另一條（兩邊斷句不一樣）時，這一句（長句）原字出現在另一條重疊時間內的某段裡，也算對得上。
    private func contained(_ stem: String, _ start: Double, _ end: Double, _ norm: String) -> Bool {
        !Self.short(norm) && recent.contains { overlaps($0, stem, start, end) && $0.norm.contains(norm) }
    }

    mutating func add(_ rows: [LiveTranscriptRow]) {
        for row in rows.sorted(by: { $0.seq < $1.seq }) where !seen.contains(row.seq) {
            seen.insert(row.seq)
            let hm = String(row.wall.prefix(5))
            switch row.status {
            case "silent": continue
            case "skipped", "failed":
                if lines.last?.skipped != true { lines.append(LiveLine(id: "\(row.seq)", wallFrom: hm, text: "", skipped: true)) }
            default:
                // 一句一句判斷：只藏對得上另一條的那幾句，對不到的一律顯示。
                // 整塊對上另一條時（斷句的地方不一樣），長句原字出現在另一條裡也算對得上；
                // 所以只有這一塊每一句都對得上，整塊才會全部藏掉——回音後面接一句「好」，「好」照樣顯示。
                let whole = Self.normalize(row.text)
                let wholeEcho = !whole.isEmpty && echo(row.stem, row.start, row.end, whole)
                let parts = Self.sentences(row.text).enumerated().map { (i: $0.offset, text: $0.element, norm: Self.normalize($0.element)) }
                    .filter { !$0.norm.isEmpty }
                let hidden = parts.map {
                    echo(row.stem, row.start, row.end, $0.norm) || (wholeEcho && contained(row.stem, row.start, row.end, $0.norm))
                }
                for (part, dup) in zip(parts, hidden) {
                    recent.append(Heard(stem: row.stem, start: row.start, end: row.end, norm: part.norm, whole: false))
                    if !dup { lines.append(LiveLine(id: "\(row.seq)-\(part.i)", wallFrom: hm, text: part.text)) }
                }
                if !whole.isEmpty { recent.append(Heard(stem: row.stem, start: row.start, end: row.end, norm: whole, whole: true)) }
            }
        }
        if lines.count > keep { lines.removeFirst(lines.count - keep) }
        if recent.count > 300 { recent.removeFirst(recent.count - 300) }
    }
}

// MARK: - 來源

/// 面板背後的資料來源。每個會改資料的動作一個方法；失敗回一句可以直接給使用者看的話。
@MainActor
protocol MeetingLiveSource: AnyObject {
    /// live-state：標題、隨手記、在場的人、點名、下一步能復原什麼。
    func state() async -> Result<LiveSnapshot, LiveError>
    func setTitle(_ text: String) async -> Result<String, LiveError>
    /// live-note；at 是開始打字那一刻。回傳引擎給的編號與時間。
    func addNote(_ text: String, at: LiveClock.Moment) async -> Result<LiveNote, LiveError>
    func removeNote(_ id: String) async -> Result<Void, LiveError>
    func addPerson(_ name: String) async -> Result<LivePerson, LiveError>
    /// 會議 App 名單的「也在場嗎？」按是／不是（照名字）。
    func confirmPerson(_ name: String) async -> Result<Void, LiveError>
    func dismissPerson(_ name: String) async -> Result<Void, LiveError>
    /// live-mark：「現在講話的是…」。who 是名字，自己是「我」；at 是按下那一刻。
    func mark(_ who: String, at: LiveClock.Moment) async -> Result<LiveMark, LiveError>
    /// live-undo：退回最近一個動作；回傳退回了什麼。
    func undo() async -> Result<LiveUndo, LiveError>
}

/// 真的來源：一個動作一個 meeting_names.py 的 live-* 指令（只有正在錄的那一場收）。
@MainActor
final class CommandMeetingLiveSource: MeetingLiveSource {
    let folder: URL
    let startedAt: Date
    let commands: MeetingCommandRunning

    init(folder: URL, startedAt: Date, commands: MeetingCommandRunning) {
        self.folder = folder; self.startedAt = startedAt; self.commands = commands
    }

    /// 引擎只收合理的時間（--host-ns 0～2⁶³−1 的整數、--wall 2000～2100 年之間的秒數），不合理整個動作會被拒（結束碼 2）。
    /// 這兩個值都是這台電腦的時鐘直接給的；萬一不合理（例如系統時間被調到很怪的年份）就不送那一個，引擎改用收到指令的時刻。
    static func when(_ at: LiveClock.Moment) -> [String] {
        var args: [String] = []
        if at.hostNs <= UInt64(Int64.max) { args += ["--host-ns", String(at.hostNs)] }
        if at.wall.isFinite, (946_684_800.0...4_102_444_800.0).contains(at.wall) { args += ["--wall", String(format: "%.3f", at.wall)] }
        return args
    }

    private func run(_ name: String, _ positional: [String], options: [String] = []) async -> Result<[String: Any], LiveError> {
        let r = await commands.run(MeetingLibrary.command(name, [folder.path] + positional, options: options))
        return r.ok ? .success(r.json) : .failure(LiveError(message: r.error ?? "沒有做成，請再試一次"))
    }

    func state() async -> Result<LiveSnapshot, LiveError> {
        await run("live-state", []).map { LiveJSON.snapshot($0, startedAt: startedAt) }
    }
    func setTitle(_ text: String) async -> Result<String, LiveError> {
        await run("live-title", [text]).map { ($0["title"] as? String) ?? text }
    }
    func addNote(_ text: String, at: LiveClock.Moment) async -> Result<LiveNote, LiveError> {
        await run("live-note", [text], options: Self.when(at)).flatMap { json in
            guard let n = json["note"] as? [String: Any], let id = n["id"] as? String else {
                return .failure(LiveError(message: "整理工具回了看不懂的結果"))
            }
            let wall = LiveJSON.hm(n["clock"])
            return .success(LiveNote(id: id, wall: wall.isEmpty ? at.display : wall, text: text))
        }
    }
    func removeNote(_ id: String) async -> Result<Void, LiveError> { await run("live-note-remove", [id]).map { _ in () } }
    func addPerson(_ name: String) async -> Result<LivePerson, LiveError> {
        await run("live-person-add", [name]).map { json in
            let p = json["person"] as? [String: Any]
            return LivePerson(id: (p?["id"] as? String) ?? "user:\(name)", name: (p?["name"] as? String) ?? name, state: .present, source: .user)
        }
    }
    func confirmPerson(_ name: String) async -> Result<Void, LiveError> { await run("live-person-confirm", [name]).map { _ in () } }
    func dismissPerson(_ name: String) async -> Result<Void, LiveError> { await run("live-person-dismiss", [name]).map { _ in () } }
    func mark(_ who: String, at: LiveClock.Moment) async -> Result<LiveMark, LiveError> {
        await run("live-mark", [who], options: Self.when(at)).map { json in
            let m = json["mark"] as? [String: Any]
            let wall = LiveJSON.hm(m?["clock"])
            return LiveMark(id: (m?["id"] as? String) ?? "", wall: wall.isEmpty ? at.display : wall, who: who)
        }
    }
    func undo() async -> Result<LiveUndo, LiveError> {
        await run("live-undo", []).map { LiveUndo(kind: ($0["undone"] as? String) ?? "", text: ($0["text"] as? String) ?? "") }
    }
}

/// 放在記憶體裡的假來源：行為照 live-* 指令（每個動作記一筆，可以一筆筆復原）。測試與出圖用。
@MainActor
final class MemoryMeetingLiveSource: MeetingLiveSource {
    private(set) var snapshot: LiveSnapshot
    private var history: [(LiveSnapshot, LiveUndo)] = []
    private var counter = 0
    /// 測試用：回傳非 nil 就讓這個動作失敗（參數是動作名稱，例如 "note"）。
    var failure: (String) -> String? = { _ in nil }
    /// 測試用：每個動作等多久才回（秒）。
    var delay: Double = 0
    private(set) var calls: [String] = []
    /// 測試用：每次動作帶來的時間。
    private(set) var moments: [LiveClock.Moment] = []

    init(startedAt: Date) {
        snapshot = LiveSnapshot(title: LiveSnapshot.defaultTitle(startedAt: startedAt))
        snapshot.people = [LiveSnapshot.me]
    }

    init(snapshot: LiveSnapshot) { self.snapshot = snapshot }

    private func nextId(_ prefix: String) -> String { counter += 1; return "\(prefix)\(counter)" }

    private func perform<T>(_ kind: String, undoText: String, _ change: (inout LiveSnapshot) -> Result<T, LiveError>) async -> Result<T, LiveError> {
        calls.append(kind)
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        if let message = failure(kind) { return .failure(LiveError(message: message)) }
        var next = snapshot
        let result = change(&next)
        if case .success = result {
            let undo = LiveUndo(kind: kind, text: undoText)
            history.append((snapshot, undo))
            next.undo = undo
            snapshot = next
        }
        return result
    }

    func state() async -> Result<LiveSnapshot, LiveError> {
        calls.append("state")
        if let message = failure("state") { return .failure(LiveError(message: message)) }
        return .success(snapshot)
    }

    func setTitle(_ text: String) async -> Result<String, LiveError> {
        await perform("title", undoText: text) { s in
            s.title = LiveTitle(text: text, source: "user"); return .success(text)
        }
    }

    func addNote(_ text: String, at: LiveClock.Moment) async -> Result<LiveNote, LiveError> {
        let id = nextId("n")
        moments.append(at)
        return await perform("note", undoText: text) { s in
            let note = LiveNote(id: id, wall: at.display, text: text)
            s.notes.append(note); return .success(note)
        }
    }

    func removeNote(_ id: String) async -> Result<Void, LiveError> {
        let text = snapshot.notes.first { $0.id == id }?.text ?? ""
        return await perform("note_remove", undoText: text) { s in
            guard let i = s.notes.firstIndex(where: { $0.id == id }) else { return .failure(LiveError(message: "沒有這一條隨手記")) }
            s.notes.remove(at: i); return .success(())
        }
    }

    func addPerson(_ name: String) async -> Result<LivePerson, LiveError> {
        let id = nextId("p")
        return await perform("person_add", undoText: name) { s in
            let p = LivePerson(id: id, name: name, state: .present, source: .user)
            s.people.append(p); return .success(p)
        }
    }

    func confirmPerson(_ name: String) async -> Result<Void, LiveError> {
        await perform("person_confirm", undoText: name) { s in
            s.absent.removeAll { $0 == name }
            if !s.people.contains(where: { $0.name == name }) {
                s.people.append(LivePerson(id: "app:\(name)", name: name, state: .present, source: .app))
            }
            return .success(())
        }
    }

    func dismissPerson(_ name: String) async -> Result<Void, LiveError> {
        await perform("person_dismiss", undoText: name) { s in
            s.people.removeAll { $0.name == name && $0.source == .app }
            if !s.absent.contains(name) { s.absent.append(name) }
            return .success(())
        }
    }

    func mark(_ who: String, at: LiveClock.Moment) async -> Result<LiveMark, LiveError> {
        let id = nextId("m")
        moments.append(at)
        return await perform("mark", undoText: who) { s in
            let m = LiveMark(id: id, wall: at.display, who: who)
            s.marks.append(m); return .success(m)
        }
    }

    func undo() async -> Result<LiveUndo, LiveError> {
        calls.append("undo")
        if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        if let message = failure("undo") { return .failure(LiveError(message: message)) }
        guard let (previous, undone) = history.popLast() else { return .failure(LiveError(message: "沒有可以退回的動作")) }
        snapshot = previous
        snapshot.undo = history.last?.1
        return .success(undone)
    }
}

// MARK: - 畫面的狀態

/// 面板看的狀態：動作先樂觀地顯示，再排隊交給來源（一次一件、照順序）；來源說失敗就退回那一個動作、顯示那句話。
@MainActor
final class MeetingLiveStore: ObservableObject {
    enum Phase: Equatable { case live, ending }

    @Published private(set) var snapshot: LiveSnapshot
    @Published private(set) var phase: Phase = .live
    /// 最近一次失敗的那句話（幾秒後自己收掉）。
    @Published private(set) var error: String?
    /// 面板上那一行「已拿掉…　復原」；幾秒後自己收掉（⌘Z 照樣能用）。
    @Published private(set) var undoOffer: String?
    @Published private(set) var pending = 0
    /// 沒存成的那筆隨手記：還給輸入框，打的字不會不見。
    @Published var returnedNote: String?
    /// 會議 App 的與會名單（只放在記憶體；不寫任何檔與偏好設定）。
    @Published private(set) var roster: [String] = []
    private var rosterMe: String?

    let startedAt: Date
    let source: MeetingLiveSource
    /// 取「這一刻」：host_ns 與牆上時間；測試可以換。
    var clock: () -> LiveClock.Moment = { LiveClock.moment() }
    var errorSeconds: Double = 6
    var undoSeconds: Double = 8

    private var fold = LiveTranscriptFold()
    private var tail: Task<Void, Never>?
    private var resolved: [String: String] = [:]
    private var localCounter = 0
    /// 排過幾件動作（含復原）：讀狀態途中有新動作，讀回來的就要跟手上的合併，不能整份覆蓋。
    private var actionCount = 0
    /// 最近一次改標題時的 actionCount。
    private var titleEditedAt = -1
    /// 這一場拿掉過的隨手記編號（暫時編號與正式編號都記）。
    private var removedNotes = Set<String>()
    private var errorTask: Task<Void, Never>?
    private var undoTask: Task<Void, Never>?

    init(source: MeetingLiveSource, startedAt: Date, initial: LiveSnapshot? = nil) {
        self.source = source
        self.startedAt = startedAt
        snapshot = initial ?? LiveSnapshot(title: LiveSnapshot.defaultTitle(startedAt: startedAt), people: [LiveSnapshot.me])
    }

    var canEdit: Bool { phase == .live }
    var present: [LivePerson] { snapshot.people.filter { $0.state == .present } }
    /// 會議 App 名單上、還沒問過的人：一次問一位。
    var suggestions: [LivePerson] {
        let known = Set(snapshot.people.map(\.name) + snapshot.absent + [rosterMe].compactMap { $0 } + ["我"])
        var seen = known
        return roster.filter { seen.insert($0).inserted }.map { LivePerson(id: "app:\($0)", name: $0, state: .suggested, source: .app) }
    }
    var canUndo: Bool { canEdit && snapshot.undo != nil }

    /// 「剛剛講到」底下那行小字；nil 就不顯示。引擎或排程器給的那句優先。
    var statusLine: String? {
        if let note = snapshot.note, !note.isEmpty { return note }
        switch snapshot.mode {
        case .behind: return "電腦有點忙，先只顯示最新一句；結束後一樣會完整整理"
        case .off: return MeetingLiveScheduler.stoppedNote
        case .paused: return "邊錄邊轉文字先暫停；結束後一樣會整理"
        case .normal: return snapshot.lines.isEmpty && snapshot.now == nil ? "剛開始，講一陣子這裡會出現逐字" : nil
        }
    }

    // MARK: 讀

    /// 打開面板時讀一次（live-state）。逐字與模式是排程器給的，留著。
    func load() async {
        let mark = actionCount
        switch await source.state() {
        case .success(let s): adopt(s, since: mark)
        case .failure(let e): show(error: "這場的資料讀不到：" + e.message)
        }
    }

    /// 讀回來的狀態。讀的途中沒有任何動作：整份採用（以來源為準）。
    /// 讀的途中有還沒送、或剛送出去的動作（讀回來的那份還沒有它們）：讀回來的跟手上的合併——
    /// 手上有、讀回來沒有的隨手記、人、點名留著；手上拿掉的不讓它回來；讀的途中改過的標題用手上的。
    private func adopt(_ fresh: LiveSnapshot, since mark: Int) {
        var s = fresh
        if !s.people.contains(where: \.isMe) { s.people.insert(LiveSnapshot.me, at: 0) }
        let local = snapshot
        if actionCount != mark || pending > 0 {
            s.notes.removeAll { removedNotes.contains($0.id) }
            let noteIds = Set(s.notes.map(\.id))
            s.notes += local.notes.filter { !noteIds.contains($0.id) && !noteIds.contains(resolved[$0.id] ?? $0.id) }
            let names = Set(s.people.map(\.name))
            s.people += local.people.filter { !names.contains($0.name) }
            let markIds = Set(s.marks.map(\.id))
            s.marks += local.marks.filter { !markIds.contains($0.id) && !markIds.contains(resolved[$0.id] ?? $0.id) }
            s.absent += local.absent.filter { !s.absent.contains($0) }
            let present = Set(s.people.map(\.name))
            s.absent.removeAll { present.contains($0) }
            if titleEditedAt > mark { s.title = local.title }
            s.undo = local.undo
        }
        s.lines = local.lines; s.now = local.now; s.mode = local.mode; s.note = local.note
        snapshot = s
    }

    /// 排程器拿到 meeting_live_step 的結果就丟進來：新的逐字（兩條聲音重複的只留一次）、即時那一句、模式、小字。
    func receive(_ feed: MeetingLiveFeed) {
        var s = snapshot
        if !feed.transcript.isEmpty {
            fold.add(feed.transcript)
            s.lines = fold.lines
        }
        if let now = feed.now { s.now = now }
        if let mode = feed.mode { s.mode = mode }
        if let note = feed.note { s.note = note }
        snapshot = s
    }

    /// 會議 App 的與會名單（MeetingSpeakerWatch 讀到的）；me 是會議 App 標的「自己」。
    func setRoster(_ names: [String], me: String?) {
        roster = names
        rosterMe = me
    }

    // MARK: 動作

    func setTitle(_ raw: String) {
        guard let text = oneLine(raw, what: "標題"), !tooLong(text, max: Self.titleMax, what: "標題") else { return }
        guard canEdit, !text.isEmpty, text != snapshot.title.text else { return }
        let old = snapshot.title
        snapshot.title = LiveTitle(text: text, source: "user")
        titleEditedAt = actionCount + 1
        enqueue(.init(kind: "title", text: text), offer: nil, failed: "標題沒有改成") { src in await src.setTitle(text).map { _ in () } }
        revert: { s in s.title = old }
    }

    /// startedTyping：開始打字那一刻；沒有就用現在。
    func addNote(_ raw: String, startedTyping: LiveClock.Moment? = nil) {
        // 隨手記可以換行；其他控制字元拿掉（引擎也會拿掉，這裡先擋一次）
        let text = Self.stripControls(raw, keepNewlines: true).trimmingCharacters(in: .whitespacesAndNewlines)
        guard canEdit, !text.isEmpty else { return }
        if tooLong(text, max: Self.noteMax, what: "隨手記", multiline: true) { returnedNote = raw; return }   // 字還給輸入框，刪短再送
        let at = startedTyping ?? clock()
        let temp = localId()
        snapshot.notes.append(LiveNote(id: temp, wall: at.display, text: text))
        enqueue(.init(kind: "note", text: text), offer: nil, failed: "這筆隨手記沒有存成", returning: text) { [weak self] src in
            let r = await src.addNote(text, at: at)
            if case .success(let note) = r { self?.settle(temp, as: note.id) { s in
                if let i = s.notes.firstIndex(where: { $0.id == temp }) { s.notes[i].id = note.id; if !note.wall.isEmpty { s.notes[i].wall = note.wall } }
            } }
            return r.map { _ in () }
        } revert: { s in s.notes.removeAll { $0.id == temp } }
    }

    func removeNote(_ id: String) {
        guard canEdit, let index = snapshot.notes.firstIndex(where: { $0.id == id }) else { return }
        let note = snapshot.notes.remove(at: index)
        removedNotes.insert(id); if let real = resolved[id] { removedNotes.insert(real) }
        enqueue(.init(kind: "note_remove", text: note.text), offer: "已拿掉「\(Self.short(note.text))」", failed: "沒有拿掉") { [weak self] src in
            await src.removeNote(self?.resolved[id] ?? id)
        } revert: { s in s.notes.insert(note, at: min(index, s.notes.count)) }
    }

    func addPerson(_ raw: String) {
        guard let name = oneLine(raw, what: "名字"), !tooLong(name, max: Self.nameMax, what: "名字") else { return }
        guard canEdit, !name.isEmpty, name != "我" else { return }
        if snapshot.people.contains(where: { $0.name == name }) { return }
        if suggestions.contains(where: { $0.name == name }) { confirm(name); return }
        let temp = localId()
        let wasAbsent = snapshot.absent
        snapshot.people.append(LivePerson(id: temp, name: name, state: .present, source: .user))
        snapshot.absent.removeAll { $0 == name }
        enqueue(.init(kind: "person_add", text: name), offer: "加了 \(name)", failed: "\(name) 沒有加進去") { [weak self] src in
            let r = await src.addPerson(name)
            if case .success(let p) = r { self?.settle(temp, as: p.id) { s in
                if let i = s.people.firstIndex(where: { $0.id == temp }) { s.people[i].id = p.id }
            } }
            return r.map { _ in () }
        } revert: { s in s.people.removeAll { $0.id == temp }; s.absent = wasAbsent }
    }

    /// 會議 App 名單上的人「也在場嗎？」按〔是〕。
    func confirm(_ name: String) {
        guard canEdit, !snapshot.people.contains(where: { $0.name == name }) else { return }
        let person = LivePerson(id: "app:\(name)", name: name, state: .present, source: .app)
        snapshot.people.append(person)
        snapshot.absent.removeAll { $0 == name }
        enqueue(.init(kind: "person_confirm", text: name), offer: "\(name) 在場", failed: "沒有記下") { src in await src.confirmPerson(name) }
        revert: { s in s.people.removeAll { $0.id == person.id } }
    }

    /// 〔不是〕：這位不在場，之後不再問。
    func dismiss(_ name: String) {
        guard canEdit, !snapshot.absent.contains(name) else { return }
        snapshot.absent.append(name)
        enqueue(.init(kind: "person_dismiss", text: name), offer: "\(name) 不在場", failed: "沒有記下") { src in await src.dismissPerson(name) }
        revert: { s in s.absent.removeAll { $0 == name } }
    }

    /// 「現在講話的是…」：記下按的這一刻。不在場的名字順便加進在場的人。
    func mark(_ raw: String) {
        guard let who = oneLine(raw, what: "名字"), !tooLong(who, max: Self.nameMax, what: "名字") else { return }
        guard canEdit, !who.isEmpty else { return }
        let at = clock()
        if !present.contains(where: { $0.name == who }) { addPerson(who) }
        let temp = localId()
        snapshot.marks.append(LiveMark(id: temp, wall: at.display, who: who))
        enqueue(.init(kind: "mark", text: who), offer: "記下了：\(at.display) 是\(who)在講", failed: "沒有記下是誰在講") { [weak self] src in
            let r = await src.mark(who, at: at)
            if case .success(let m) = r { self?.settle(temp, as: m.id) { s in
                if let i = s.marks.firstIndex(where: { $0.id == temp }) { s.marks[i].id = m.id }
            } }
            return r.map { _ in () }
        } revert: { s in s.marks.removeAll { $0.id == temp } }
    }

    /// 復原：排在還沒送完的動作後面；做成了就重讀一次（以來源為準）。
    func undo() {
        guard canUndo else { return }
        hideUndoOffer()
        let previous = tail
        pending += 1
        actionCount += 1
        tail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let r = await self.source.undo()
            self.pending -= 1
            switch r {
            case .success:
                let mark = self.actionCount
                if case .success(let s) = await self.source.state() { self.adopt(s, since: mark) }
            case .failure(let e):
                self.show(error: "沒有復原：" + e.message)
            }
        }
    }

    /// 錄音結束：不再收新動作，已經排隊的最多等 timeout 秒送完（沒有排隊的就不等）。
    func end(timeout: Double = 2) async {
        guard phase == .live else { return }
        phase = .ending
        hideUndoOffer()
        guard let tail, pending > 0 else { return }
        // 送完或時間到，哪個先到就往下走（卡住的來源不會讓收尾一直等）
        final class Once { var done = false }
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let finish: @MainActor () -> Void = {
                guard !once.done else { return }
                once.done = true
                continuation.resume()
            }
            Task { @MainActor in await tail.value; finish() }
            Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); finish() }
        }
    }

    /// 等目前排隊的動作都送完（測試用）。
    func drain() async { await tail?.value }

    func dismissError() { errorTask?.cancel(); error = nil }

    // MARK: 內部

    private func localId() -> String { localCounter += 1; return "local-\(localCounter)" }

    private func settle(_ temp: String, as real: String, _ change: (inout LiveSnapshot) -> Void) {
        resolved[temp] = real
        var s = snapshot; change(&s); snapshot = s
    }

    /// undo：做成之後「復原」會退回的那一步；offer：面板上要不要出現那一行「…　復原」。
    private func enqueue(_ undo: LiveUndo, offer: String?, failed: String, returning: String? = nil,
                         _ send: @escaping (MeetingLiveSource) async -> Result<Void, LiveError>,
                         revert: @escaping (inout LiveSnapshot) -> Void) {
        let previous = tail
        pending += 1
        actionCount += 1
        tail = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            let r = await send(self.source)
            self.pending -= 1
            switch r {
            case .success:
                self.snapshot.undo = undo
                if let offer, self.phase == .live { self.offerUndo(offer) }
            case .failure(let e):
                var s = self.snapshot; revert(&s); self.snapshot = s
                if let returning { self.returnedNote = returning }
                self.show(error: failed + "：" + e.message)
            }
        }
    }

    private func show(error message: String) {
        error = message
        errorTask?.cancel()
        let seconds = errorSeconds
        errorTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            self?.error = nil
        }
    }

    private func offerUndo(_ text: String) {
        undoOffer = text
        undoTask?.cancel()
        let seconds = undoSeconds
        undoTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) } catch { return }
            self?.undoOffer = nil
        }
    }

    private func hideUndoOffer() { undoTask?.cancel(); undoOffer = nil }

    /// 名字與標題：一行字。有換行就不送（引擎也不收），顯示一句話；其他控制字元拿掉。nil＝擋下來了。
    private func oneLine(_ raw: String, what: String) -> String? {
        let text = Self.stripControls(raw, keepNewlines: true).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("\n") {   // VT、FF、NEL、U+2028、U+2029 也算換行（同引擎）
            show(error: "\(what)裡不能換行，請改成一行")
            return nil
        }
        return Self.stripControls(text, keepNewlines: false).trimmingCharacters(in: .whitespaces)
    }

    /// 跟引擎一樣：換行類的字元（CR、VT、FF、NEL、U+2028、U+2029）都當換行；拿掉控制字元（Cc）、文字方向控制字元、
    /// 看不見的零寬空白（U+200B、U+2060、BOM、U+180E）；表情符號裡的連接字元（ZWJ、ZWNJ、變體選擇符）留著。
    /// keepNewlines 是 false 時換行也拿掉（呼叫的地方已經先擋了換行）。
    static func stripControls(_ text: String, keepNewlines: Bool) -> String {
        let unified = unifyLineBreaks(text).replacingOccurrences(of: "\t", with: " ")   // tab 當一個空白（同引擎）
        return String(String.UnicodeScalarView(unified.unicodeScalars.filter { u in
            if keepNewlines && u == "\n" { return true }
            if u.properties.generalCategory == .control { return false }
            return !bidiControls.contains(u.value) && !invisible.contains(u.value)
        }))
    }
    private static let bidiControls: Set<UInt32> = [0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
    private static let invisible: Set<UInt32> = [0x200B, 0x2060, 0xFEFF, 0x180E]
    private static let lineBreaks: Set<UInt32> = [0x0D, 0x0B, 0x0C, 0x85, 0x2028, 0x2029]

    /// 引擎當成換行的字元一律換成 \n（\r\n 算一個）。
    static func unifyLineBreaks(_ text: String) -> String {
        let crlf = text.replacingOccurrences(of: "\r\n", with: "\n")
        return String(String.UnicodeScalarView(crlf.unicodeScalars.map { lineBreaks.contains($0.value) ? "\n" : $0 }))
    }

    /// 引擎的字數上限（docs/MEETING.md）：標題 80、隨手記 500、名字 40。
    static let titleMax = 80, noteMax = 500, nameMax = 40

    /// 照引擎的算法數字數：每行拿掉控制字元、空白併成一個；隨手記空行不算、行與行之間算一個換行；數 Unicode 字元。
    static func engineLength(_ text: String, multiline: Bool) -> Int {
        let lines = unifyLineBreaks(text).split(separator: "\n", omittingEmptySubsequences: false)
            .map { stripControls(String($0), keepNewlines: false).split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let joined = multiline ? lines.filter { !$0.isEmpty }.joined(separator: "\n") : lines.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return joined.unicodeScalars.count
    }

    /// 超過引擎的上限就先擋（送出去也會被拒），講清楚最多幾個字。
    private func tooLong(_ text: String, max: Int, what: String, multiline: Bool = false) -> Bool {
        guard Self.engineLength(text, multiline: multiline) > max else { return false }
        show(error: "\(what)太長了（最多 \(max) 字）")
        return true
    }

    static func short(_ text: String, limit: Int = 12) -> String {
        text.count <= limit ? text : String(text.prefix(limit)) + "…"
    }
}
