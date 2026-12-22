import Foundation

// 修字與學詞的資料層（2026-11-28 第一批其餘）：改這句、全部取代、可能聽錯的詞、「要改什麼？」、只重寫重點、會議用詞與自動換字。
// 一律走 engine/meeting_names.py 的指令（契約在 journey/brief-batch1b.md）：機器只提議，人按了才改；改之前一定先列出每一處。
// 會改資料的都可以用記錄頁的「復原」一步步退。這裡不碰口述的任何東西（不寫 vocabulary.local.json、不叫 VoiceStore）。

/// 「這一場可能聽錯的詞」的一條提議（suggest-fixes）。
struct MeetingWordSuggestion: Identifiable, Equatable {
    let from: String
    let to: String
    let count: Int
    /// same：唸起來一樣；near：很像（只差聲調或常混的音）。
    let confidence: String
    let why: String
    var id: String { from + "\u{1}" + to }

    init(from: String, to: String, count: Int, confidence: String = "same", why: String = "") {
        self.from = from; self.to = to; self.count = count; self.confidence = confidence; self.why = why
    }

    static func parse(_ rows: [[String: Any]]) -> [MeetingWordSuggestion] {
        rows.compactMap { r in
            guard let from = r["from"] as? String, let to = r["to"] as? String,
                  !from.isEmpty, !to.isEmpty, from != to else { return nil }
            return MeetingWordSuggestion(from: from, to: to, count: MeetingFiles.count(r["count"]),
                                         confidence: r["confidence"] as? String ?? "same", why: r["why"] as? String ?? "")
        }
    }
}

/// 這一場出現的英文詞（spot-words；之後可能也有中文詞，lang 是 zh）。只是讓人一眼掃到「NCP 115」，按了才開取代卡。
struct MeetingSpotWord: Identifiable, Equatable {
    let text: String
    let count: Int
    var lang: String = "en"
    var id: String { text }

    static func parse(_ rows: [[String: Any]]) -> [MeetingSpotWord] {
        rows.compactMap { r in
            guard let text = r["text"] as? String, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return MeetingSpotWord(text: text, count: MeetingFiles.count(r["count"]), lang: r["lang"] as? String ?? "en")
        }
    }
}

/// 確認卡上的一處（replace-preview 的 hits）。
struct MeetingReplaceHit: Identifiable, Equatable {
    let id: String
    /// transcript／notes／title
    let place: String
    let line: Int?
    let start: Double?
    let speaker: String?
    /// 重點裡的哪一節：概述／重點／待辦／決定…
    let section: String?
    let before: String
    let match: String
    let after: String
    /// 這一處是某個比較長的詞的一部分（例如要把「客」改成「獲客」、這裡本來就是「獲客」）：確認卡預設不勾。
    var inside: String? = nil
    /// 重點那幾處所在的小標。
    var topic: String? = nil

    static func parse(_ rows: [[String: Any]]) -> [MeetingReplaceHit] {
        rows.compactMap { r in
            guard let id = r["id"] as? String, !id.isEmpty else { return nil }
            return MeetingReplaceHit(id: id, place: r["where"] as? String ?? "transcript",
                                     line: (r["line"] as? NSNumber)?.intValue, start: MeetingFiles.number(r["start"]),
                                     speaker: r["speaker"] as? String, section: r["section"] as? String,
                                     before: r["before"] as? String ?? "", match: r["match"] as? String ?? "", after: r["after"] as? String ?? "",
                                     inside: (r["inside"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                     topic: (r["topic"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        }
    }

    /// 這一處在哪：逐字稿（時間）／重點裡的哪一節／標題。
    var placeLabel: String {
        switch place {
        case "title": return "標題"
        case "notes": return section.flatMap { $0.isEmpty ? nil : $0 } ?? "重點"
        // 0.9.19 新骨架裡的字：section 是那一區的名字（這一場在談什麼／議題／還沒談完的）；議題名另外顯示在原文上面（topic）
        case "outline": return section.flatMap { $0.isEmpty ? nil : $0 } ?? "重點"
        default: return "逐字稿"
        }
    }
}

struct MeetingReplacePreview: Equatable {
    let from: String
    let to: String
    let total: Int
    /// 以後的會議本來就會這樣換（已經學過）。
    let learned: Bool
    let hits: [MeetingReplaceHit]
    let warnings: [String]
    /// 預覽當下這一場的樣子（引擎給的碼）；改的時候帶回去，看過之後又被改過就不改。
    var check: String? = nil

    init(from: String, to: String, total: Int, learned: Bool, hits: [MeetingReplaceHit], warnings: [String], check: String? = nil) {
        self.from = from; self.to = to; self.total = total; self.learned = learned; self.hits = hits; self.warnings = warnings; self.check = check
    }

    init(json: [String: Any], from: String, to: String) {
        let hits = MeetingReplaceHit.parse(json["hits"] as? [[String: Any]] ?? [])
        self.init(from: json["from"] as? String ?? from, to: json["to"] as? String ?? to,
                  total: max(MeetingFiles.count(json["total"]), hits.count), learned: json["learned"] as? Bool ?? false,
                  hits: hits, warnings: (json["warnings"] as? [String] ?? []).filter { !$0.isEmpty },
                  check: (json["check"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// 逐字稿在前（照時間）、再來重點、最後標題。
    var ordered: [MeetingReplaceHit] {
        func rank(_ h: MeetingReplaceHit) -> Int { h.place == "transcript" ? 0 : (h.place == "notes" || h.place == "outline") ? 1 : 2 }
        return hits.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if ra != rb { return ra < rb }
            if ra == 0, let x = a.element.start, let y = b.element.start, x != y { return x < y }
            return a.offset < b.offset
        }.map(\.element)
    }
}

/// 一張確認卡的狀態。同一張卡從頭到尾 id 不變（換下一個詞時內容就地換，按鈕不會被換掉）。
struct MeetingReplaceAsk: Identifiable, Equatable {
    enum Phase: Equatable { case form, loading, card, failed(String) }
    enum Origin: Equatable { case typed, suggestions, sentence }
    var id: String { "replace" }
    var phase: Phase
    var from: String
    var to: String
    var preview: MeetingReplacePreview?
    /// 使用者取消勾的那幾處（不改）。
    var skipped: Set<String> = []
    /// 以後的會議都這樣寫。
    var learn = true
    var origin: Origin = .typed
    /// 後面還要一個一個看的（可能聽錯的詞、一句話裡好幾組）。
    var queue: [MeetingWordSuggestion] = []
    /// 「第 2／5 個」：這一輪一共幾個、現在第幾個（從 1 數）。
    var position = 1
    var total = 1
    /// 剛做完的那一個（卡片上方一行小字：「改好了：貨客 → 獲客，8 處」）。
    var lastDone: String? = nil
    /// 為什麼提這一個（提議的 why：「唸起來跟你的詞「獲客」一樣」）。
    var why: String? = nil
    /// 卡片開著時出的錯：寫在卡片裡（上層的提示框在卡片開著時可能看不到）。
    var error: String? = nil

    /// 眼前這張清單不是用現在兩格的字找出來的（他剛改了字、還沒重新找好）：這時候按下去不改。
    var stale: Bool {
        guard let p = preview else { return false }
        return p.from != cleanFrom || p.to != cleanTo
    }

    /// 會被改到的處數。
    var chosen: Int { (preview?.hits.filter { !skipped.contains($0.id) }.count) ?? 0 }
    var cleanFrom: String { from.trimmingCharacters(in: .whitespacesAndNewlines) }
    var cleanTo: String { to.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 主按鈕的字（表單、找、確認、做不了，都是同一顆按鈕）。
    var primaryTitle: String {
        switch phase {
        case .form: return "看看有幾處"
        case .loading: return "稍等一下"
        case .card: return stale ? "正在重新找…" : chosen == 0 ? "都不改" : "改 \(chosen) 處"
        case .failed: return "再找一次"
        }
    }
}

/// 逐字稿正在改的那一句與改到一半的字。放在資料層（MeetingLibrary.lineEditor）而不是逐字稿畫面的 @State：
/// 視窗跨過兩欄／單欄時逐字稿畫面會重建，改到一半的字不能跟著不見。只對同一場有效（換一場就當沒在改）。
@MainActor
final class MeetingLineEditor: ObservableObject {
    @Published private(set) var folder: URL?
    @Published private(set) var line: Int?
    @Published var draft = ""
    @Published var selection = ""

    /// 這一場正在改哪一句（別場的不算）。
    func editing(in folder: URL) -> Int? { self.folder == folder ? line : nil }

    func begin(_ folder: URL, line: Int, text: String) {
        self.folder = folder; self.line = line; draft = text; selection = ""
    }

    func end() { line = nil; selection = "" }
}

/// 會議用詞與自動換字（terms-show）。
struct MeetingTermsList: Equatable {
    struct Replacement: Identifiable, Equatable {
        let from: String
        let to: String
        var on: Bool
        var id: String { from }
    }
    var terms: [String]
    var replacements: [Replacement]
    var problems: [String]
    /// 「以後都不要提」的那幾組（可能聽錯的詞不再提）。
    struct NotPair: Identifiable, Equatable { let from: String; let to: String; var id: String { from + "\u{1}" + to } }
    var not: [NotPair] = []

    init(terms: [String] = [], replacements: [Replacement] = [], problems: [String] = []) {
        self.terms = terms; self.replacements = replacements; self.problems = problems
    }

    init(json: [String: Any]) {
        terms = (json["terms"] as? [Any] ?? []).compactMap { ($0 as? [String: Any])?["text"] as? String ?? $0 as? String }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        replacements = (json["replacements"] as? [[String: Any]] ?? []).compactMap { r in
            guard let from = r["from"] as? String, let to = r["to"] as? String else { return nil }
            return Replacement(from: from, to: to, on: r["on"] as? Bool ?? true)
        }
        problems = (json["problems"] as? [Any] ?? []).compactMap { $0 as? String ?? ($0 as? [String: Any])?["text"] as? String }
        not = (json["not"] as? [[String: Any]] ?? []).compactMap { r in
            guard let from = r["from"] as? String, let to = r["to"] as? String, !from.isEmpty else { return nil }
            return NotPair(from: from, to: to)
        }
    }
}

/// 正在只重寫重點的那一場：開始前記下的東西，用來判斷好了沒、讀進度。
struct MeetingResummarizeRun: Equatable {
    let folder: URL
    let began: Date
    /// 開始前 process.json 的 resummarize.at（變了就是做好了）。
    let before: String?
    /// 開始前 process.log 有多長（只讀這一輪新寫的進度行）。
    let logOffset: UInt64
    /// 「第 4／26 段」。
    var detail: String? = nil
    /// 為什麼重寫（「改成一個人講了」）；好了的時候一起講。
    var why: String? = nil
    /// 從「這一場好像只有你在講」那一條按的：做不成時錯誤寫在那一條上（提示條一定還在）。
    var fromHint = false

    static func stamp(_ folder: URL) -> String? {
        guard let r = MeetingFiles.json(folder.appendingPathComponent("process.json"))?["resummarize"] as? [String: Any],
              let at = r["at"] else { return nil }
        return "\(at)"
    }

    static func logSize(_ folder: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("process.log").path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// 從 process.log 這一輪新寫的部分找最後一行「[整理] 第 4/26 …」→「第 4／26 段」。
    static func progress(_ folder: URL, from offset: UInt64) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: folder.appendingPathComponent("process.log")) else { return nil }
        defer { try? handle.close() }
        try? handle.seek(toOffset: offset)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        // 重點寫完之後背景行程接著整理說定的事與議題（0.9.19）：「[議題] 第 x/y 塊」「[議題] 寫好第 x 個議題，共 y 個」；
        // 看不懂的行（「[議題] 取向量沒有做成…」、「[整理] 重整重點完成」）跳過，留最後一個看得懂的
        for line in text.components(separatedBy: "\n").reversed() {
            if line.hasPrefix("[議題]") {
                if let n = numbers(line, #"寫好第 \d+ 個議題，共 \d+ 個"#) { return "說定的事與議題：寫好 \(n.0)／\(n.1) 個議題" }
                if let n = numbers(line, #"^\[議題\] 第 \d+/\d+ 塊"#) { return "說定的事與議題：第 \(n.0)／\(n.1) 塊" }
            } else if line.hasPrefix("[整理]"), let n = numbers(line, #"第 \d+/\d+"#) {
                return "第 \(n.0)／\(n.1) 段"
            }
        }
        return nil
    }

    /// 一行裡符合 pattern 那一段的頭兩個數字。
    private static func numbers(_ line: String, _ pattern: String) -> (Substring, Substring)? {
        guard let r = line.range(of: pattern, options: .regularExpression) else { return nil }
        let digits = line[r].split(whereSeparator: { !$0.isNumber })
        return digits.count >= 2 ? (digits[0], digits[1]) : nil
    }
}

// MARK: - 資料層

@MainActor
extension MeetingLibrary {

    // MARK: 可能聽錯的詞

    /// 打開一場、或逐字稿的字變了，才重新問引擎（同一份逐字稿不重問；引擎那邊也有快取）。
    func refreshWordSuggestionsIfNeeded(_ detail: MeetingDetail) {
        guard detail.processed else { wordSuggestions = []; spotWords = []; wordSuggestionsKey = nil; return }
        let key = detail.folder.path + "\u{1}" + String(detail.lines.map(\.text).joined(separator: "\n").hashValue)
        guard key != wordSuggestionsKey else { return }
        if wordSuggestionsKey?.hasPrefix(detail.folder.path + "\u{1}") != true { wordSuggestions = []; spotWords = [] }
        wordSuggestionsKey = key
        Task { await loadWordSuggestions(detail.folder) }
    }

    /// 問引擎這一場可能聽錯的詞。問不到（舊引擎、這場不能改）就是沒有，不跳訊息。
    func loadWordSuggestions(_ folder: URL) async {
        let result = await run(Self.command("suggest-fixes", [folder.path]))
        guard openFolder == folder else { return }
        let rows = result.ok ? MeetingWordSuggestion.parse(result.json["suggestions"] as? [[String: Any]] ?? []) : []
        let next = Self.stillThere(rows, in: detail)
        if next != wordSuggestions { wordSuggestions = next }
        let words = await run(Self.command("spot-words", [folder.path]))
        guard openFolder == folder else { return }
        let spotted = words.ok ? MeetingSpotWord.parse(words.json["words"] as? [[String: Any]] ?? []) : []
        let present = spotted.filter { w in detail?.lines.contains { $0.text.contains(w.text) } ?? true }
        if present != spotWords { spotWords = present }
    }

    /// 只留逐字稿裡真的還有的（剛改完、引擎還沒重算時，畫面先把改掉的拿掉）。次數多的在前。
    static func stillThere(_ rows: [MeetingWordSuggestion], in detail: MeetingDetail?) -> [MeetingWordSuggestion] {
        guard let detail else { return rows }
        return rows.filter { s in detail.lines.contains { $0.text.contains(s.from) } }
            .enumerated().sorted { a, b in
                a.element.count != b.element.count ? a.element.count > b.element.count : a.offset < b.offset
            }.map(\.element)
    }

    /// 這一場不再提（--always：以後每一場都不提）。兩種都算一步，右上角的復原退得回去。
    func dismissWordSuggestion(_ s: MeetingWordSuggestion, always: Bool) async {
        guard let folder = openFolder else { return }
        guard let error = await dismissFix(folder, s, always: always) else {
            show(always ? "以後都不會再提「\(s.from) → \(s.to)」" : "這一場不再提「\(s.from) → \(s.to)」")
            return
        }
        message = error
    }

    /// 叫引擎不再提一組；沒做成回那句錯。引擎回 {dismissed, always}（沒有 changed），兩種都可以 undo
    /// （undone:"dismiss_fix"；--always 的連用詞檔的 not 一起退），所以兩種都記一步。
    func dismissFix(_ folder: URL, _ s: MeetingWordSuggestion, always: Bool) async -> String? {
        let result = await run(Self.command("dismiss-fix", [folder.path, s.from, s.to], options: always ? ["--always"] : []))
        guard result.ok else { return result.error ?? "沒有改成，請再試一次" }
        wordSuggestions.removeAll { $0.id == s.id }
        let label = (always ? "以後都不再提" : "這一場不再提") + "「\(s.from) → \(s.to)」"
        undoSteps[folder.lastPathComponent, default: []].append(UndoStep(action: "dismiss_fix", label: label))
        await reloadDetail()        // 右上角的復原跟著出現
        return nil
    }

    // MARK: 確認卡

    /// 打開空白的「全部取代」（from 可以先填好，例如逐字稿選中的字）。
    func openReplaceForm(from: String = "", to: String = "") {
        guard !resummarizingOpen else { message = Self.busyNotes; return }
        replaceAsk = MeetingReplaceAsk(phase: .form, from: from, to: to, preview: nil)
    }

    /// 從「可能聽錯的詞」開始一個一個看：從點的那一個開始，後面接著其他的。
    func reviewSuggestions(startingAt first: MeetingWordSuggestion) async {
        guard !resummarizingOpen else { message = Self.busyNotes; return }
        let rest = wordSuggestions.filter { $0.id != first.id }
        replaceAsk = MeetingReplaceAsk(phase: .loading, from: first.from, to: first.to, preview: nil, origin: .suggestions,
                                       queue: rest, position: 1, total: rest.count + 1, why: first.why.isEmpty ? nil : first.why)
        await loadPreview()
    }

    /// 找出這一場每一處（只看不改）。找不到、引擎說不行，都留在同一張卡上講。
    func loadPreview() async {
        replacePreviewTask?.cancel(); replacePreviewTask = nil
        guard let folder = openFolder, var ask = replaceAsk else { return }
        let from = ask.cleanFrom, to = ask.cleanTo
        if from.isEmpty || to.isEmpty {
            ask.phase = .form; ask.preview = nil; replaceAsk = ask
            return
        }
        if from == to { ask.phase = .failed("要改的字跟改成的字一樣，沒有東西要改。"); ask.preview = nil; replaceAsk = ask; return }
        ask.phase = .loading; replaceAsk = ask
        let result = await run(Self.command("replace-preview", [folder.path, from, to]))
        // 卡片已經關掉、或找的時候他又改了字（那一次會另外再找）：這一份不用
        guard var now = replaceAsk, now.cleanFrom == from, now.cleanTo == to else { return }
        guard result.ok else { now.phase = .failed(result.error ?? "沒有找成，請再試一次"); replaceAsk = now; return }
        let preview = MeetingReplacePreview(json: result.json, from: from, to: to)
        if preview.hits.isEmpty {
            now.phase = .failed("這一場找不到「\(from)」。")
            now.preview = nil
            replaceAsk = now
            return
        }
        now.preview = preview
        // 是別的詞的一部分的那幾處（「獲客」裡的「客」）先不勾
        now.skipped = Set(preview.hits.filter { $0.inside != nil }.map(\.id))
        // 會改到很多別的詞（只有一個字之類）：「以後都這樣寫」預設不勾
        now.learn = preview.warnings.isEmpty && !preview.learned
        now.phase = .card
        replaceAsk = now
    }

    /// 卡片上的主按鈕：表單→找、確認→改、找不到→再找一次。清單不是用眼前兩格的字找的：不改，馬上重新找。
    func replacePrimary() async {
        guard let ask = replaceAsk else { return }
        replaceAsk?.error = nil
        switch ask.phase {
        case .form, .failed: await loadPreview()
        case .loading: return
        case .card:
            if ask.stale { await loadPreview(); return }
            if ask.chosen == 0 { await nextInQueue(done: nil) } else { await confirmReplace() }
        }
    }

    /// 卡片上兩格的字改了：已經列出清單（或找不到）的話，停 0.3 秒沒再打字就用新的字重新找。
    /// 重新找好之前，主按鈕顯示「正在重新找…」，按了不改。
    func editReplaceText(from: String? = nil, to: String? = nil) {
        guard var ask = replaceAsk else { return }
        if let from { ask.from = from }
        if let to { ask.to = to }
        guard ask != replaceAsk else { return }
        ask.error = nil
        // 改回跟清單一樣的字（例如重新找的途中又改回原字）：清單本來就是用這兩個字找的，直接回到可以確認
        if ask.phase == .loading, let p = ask.preview, p.from == ask.cleanFrom, p.to == ask.cleanTo {
            replacePreviewTask?.cancel(); replacePreviewTask = nil
            ask.phase = .card
            replaceAsk = ask
            return
        }
        replaceAsk = ask
        let searched: Bool
        switch ask.phase {
        case .form: searched = false
        case .card, .failed, .loading: searched = true
        }
        guard searched else { return }
        replacePreviewTask?.cancel()
        replacePreviewTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, let self, let now = self.replaceAsk else { return }
            let failed: Bool = { if case .failed = now.phase { return true } else { return false } }()
            if now.preview == nil || now.stale || failed || now.phase == .loading {
                await self.loadPreview()
            }
        }
    }

    /// 照卡片改：只改勾著的那幾處（沒勾的用 --skip 跳過）；勾了「以後都這樣寫」就學起來。改完一張卡接下一個。
    func confirmReplace() async {
        guard let folder = openFolder, let ask = replaceAsk, let preview = ask.preview, ask.phase == .card, ask.chosen > 0 else { return }
        guard !resummarizingOpen else { replaceAsk?.error = Self.busyNotes; return }
        // 送出前再核一次：清單一定是用眼前這兩個字找出來的，不是就先重新找、不改
        guard preview.from == ask.cleanFrom, preview.to == ask.cleanTo else { await loadPreview(); return }
        let to = preview.to
        var options: [String] = []
        let skip = preview.hits.map(\.id).filter { ask.skipped.contains($0) }
        if !skip.isEmpty { options += ["--skip", skip.joined(separator: ",")] }
        let learn = ask.learn && !preview.learned
        if learn { options.append("--learn") }
        if let check = preview.check { options += ["--check", check] }
        var busy = ask; busy.phase = .loading; replaceAsk = busy
        let label = "把「\(preview.from)」改成「\(to)」（\(ask.chosen) 處）"
        guard let result = await change(Self.command("replace", [folder.path, preview.from, to], options: options), action: "replace",
                                        label: label, short: Self.undoShort(from: preview.from, to: to, count: ask.chosen), reload: false) else {
            // 卡片開著：錯誤寫在卡片裡，不另外跳上層的提示框
            let failure = lastFailure
            message = nil
            if failure?.code == "stale_preview" {
                // 看過之後這場又被改過（引擎核對 --check 不符）：重找一次，讓他看最新的每一處
                await reloadDetail(); await loadPreview()
                replaceAsk?.error = "這一場在你看過之後又改過了，下面是最新的每一處，再看一次。"
                return
            }
            if var back = replaceAsk { back.phase = .card; back.error = failure?.error ?? "沒有改成，請再試一次"; replaceAsk = back }
            return
        }
        // 標題換了（title_changed）不算在 changed／notes_changed 裡：照預覽裡勾著的標題那幾處補上，三個數字才一樣
        let titleHits = preview.hits.filter { $0.id.hasPrefix("ti:") && !ask.skipped.contains($0.id) }.count
        let titles = result.json["title_changed"] as? Bool == true ? max(1, titleHits) : 0
        let changed = MeetingFiles.count(result.json["changed"]) + MeetingFiles.count(result.json["notes_changed"]) + titles
        let learned = result.json["learned"] as? Bool == true && learn
        if learned {
            let key = folder.lastPathComponent
            if var last = undoSteps[key]?.popLast() { last.learnedReplacement = preview.from; undoSteps[key]?.append(last) }
        }
        let count = changed > 0 ? changed : ask.chosen
        // replace 一定回 warnings（通常是空的；例：換完標題會超過 80 字，標題不換）
        let warnings = (result.json["warnings"] as? [String] ?? []).filter { !$0.isEmpty }
        let text = "改了 \(count) 處" + (learned ? "，以後的會議都會這樣寫" : "") + warnings.map { "。" + $0 }.joined()
        wordSuggestions.removeAll { $0.from == preview.from }
        await reloadDetail()
        Task { await refresh() }
        show(text, seconds: 8, action: { [weak self] in await self?.undo() })
        await nextInQueue(done: "改好了：\(preview.from) → \(to)，\(count) 處")
    }

    /// 這一個不用改（從可能聽錯的詞來的：這一場不再提），接下一個。
    func skipCurrent() async {
        guard let ask = replaceAsk else { return }
        if ask.origin == .suggestions, let match = wordSuggestions.first(where: { $0.from == ask.cleanFrom }) {
            guard let folder = openFolder else { return }
            if let error = await dismissFix(folder, match, always: false) { replaceAsk?.error = error; return }
        }
        await nextInQueue(done: nil)
    }

    /// 換下一個要看的（同一張卡就地換）；沒有了就關卡片。佇列裡已經不在逐字稿的跳過。
    func nextInQueue(done: String?) async {
        guard var ask = replaceAsk else { return }
        var queue = ask.queue
        while let next = queue.first {
            queue.removeFirst()
            let there = detail?.lines.contains { $0.text.contains(next.from) } ?? true
            if !there { continue }
            ask.queue = queue
            ask.from = next.from; ask.to = next.to
            ask.preview = nil; ask.skipped = []; ask.error = nil
            ask.position = min(ask.total, ask.position + 1)
            ask.lastDone = done
            ask.why = next.why.isEmpty ? nil : next.why
            ask.phase = .loading
            replaceAsk = ask
            await loadPreview()
            return
        }
        replaceAsk = nil
    }

    func closeReplace() { replacePreviewTask?.cancel(); replacePreviewTask = nil; replaceAsk = nil }

    /// 右上角復原按鈕上的短字：「貨客 → 獲客（8 處）」；很長的詞兩邊各自截斷（不會把後面的處數截掉）。
    static func undoShort(from: String, to: String, count: Int) -> String {
        func cut(_ s: String) -> String { s.count > 8 ? String(s.prefix(8)) + "…" : s }
        return "\(cut(from)) → \(cut(to))（\(count) 處）"
    }

    /// 復原按鈕上的字（一行放得下）。
    var undoButtonText: String? {
        guard let folder = openFolder, detail?.canUndo == true else { return nil }
        let step = undoSteps[folder.lastPathComponent]?.last
        return "復原：" + (step?.short ?? Self.short(step?.label ?? "上一步", limit: 18))
    }

    // MARK: 改這句

    /// 改一句：只改字，開始結束時間與說話者不動（點那一句照樣從同一個地方聽）。畫面先換上，失敗再換回來。
    @discardableResult
    func editLine(_ line: MeetingLine, to text: String) async -> Bool {
        guard let folder = openFolder else { return false }
        let clean = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean != line.text else { return true }
        guard !clean.isEmpty else { message = "一句不能是空的。不要這句的話，可以只留幾個字。"; return false }
        guard !resummarizingOpen else { message = Self.busyNotes; return false }
        let original = detail?.lines.first { $0.id == line.id }
        if let i = detail?.lines.firstIndex(where: { $0.id == line.id }) {
            detail?.lines[i].text = clean
            detail?.lines[i].edited = true
            if detail?.lines[i].heard == nil { detail?.lines[i].heard = line.text }
        }
        // 認「開始＋結束時間都一樣的那一句」（兩條聲音重疊時，中間的時間可能落在別句）
        // 送開始、--end、--index（那一句在 segments 的位置），三個都對上同一句才改
        let result = await change(Self.command("edit-line", [folder.path, Self.seconds(line.start), clean],
                                               options: ["--end", Self.seconds(line.end), "--index", String(line.id)]),
                                  action: "edit_line", label: "改這句「\(Self.short(line.text))」")
        if result == nil {
            if lastFailure?.code == "line_not_found" { message = Self.lineMoved; await reloadDetail(); return false }
            if let original, detail?.folder == folder, let i = detail?.lines.firstIndex(where: { $0.id == line.id }) { detail?.lines[i] = original }
            return false
        }
        // 自己再擋一道：引擎說改的不是這一句，就把那一步退回去、重讀，不讓別句被蓋掉
        if let back = result?.json["line"] as? [String: Any],
           let s = MeetingFiles.number(back["start"]), let e = MeetingFiles.number(back["end"]),
           abs(s - line.start) > 0.005 || abs(e - line.end) > 0.005 || (back["index"] != nil && MeetingFiles.count(back["index"]) != line.id) {
            if !Self.saidFalse(result?.json["changed"]) {
                let undone = await run(Self.command("undo", [folder.path]))
                if undone.ok, undoSteps[folder.lastPathComponent]?.last?.action == "edit_line" { undoSteps[folder.lastPathComponent]?.removeLast() }
            }
            message = Self.lineMoved
            await reloadDetail()
            return false
        }
        if detail?.folder == folder, let json = result?.json {
            // 存進去的樣子（引擎會剝掉控制字元、tab 變空白）
            if let saved = (json["line"] as? [String: Any])?["text"] as? String, let i = detail?.lines.firstIndex(where: { $0.id == line.id }) {
                detail?.lines[i].text = saved
            }
            if json["notes_stale"] as? Bool == true { detail?.notesStale = true }
            if json["edits_since_summary"] != nil { detail?.editsSinceSummary = MeetingFiles.count(json["edits_since_summary"]) }
            else { detail?.editsSinceSummary += 1 }
        }
        return true
    }

    static let lineMoved = "這一句剛剛有變動，請再改一次"

    /// 「存好」：收起輸入框、送出；沒改成就把草稿放回去讓他接著改。
    func commitLineEdit(_ line: MeetingLine, text: String) async {
        guard let folder = openFolder, lineEditor.editing(in: folder) == line.id else { return }
        lineEditor.end()
        // 沒改成：草稿放回去；但等的時候他已經開始改另一句（或同一句又重開了），就不蓋掉他手上的
        if !(await editLine(line, to: text)), lineEditor.editing(in: folder) == nil {
            lineEditor.begin(folder, line: line.id, text: text)
        }
    }

    /// 秒數照原樣送（不四捨五入），引擎比對開始與結束時間才對得上。
    static func seconds(_ value: Double) -> String { "\(value)" }

    // MARK: 「要改什麼？」

    /// 打一句「把貨客都改成獲客」：引擎用固定句型拆出要改的字，照樣出確認卡（不會直接改）。
    /// 拆不出來：只打了一個詞就當成要改的字、打開「全部取代」；其他講一句怎麼打。回傳要不要清掉輸入框。
    @discardableResult
    func askFix(_ sentence: String) async -> Bool {
        let clean = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, openFolder != nil else { return false }
        guard !resummarizingOpen else { message = Self.busyNotes; return false }
        let result = await run(Self.command("parse-fix", [clean]))
        let pairs = (result.json["pairs"] as? [[String: Any]] ?? []).compactMap { p -> MeetingWordSuggestion? in
            guard let a = p["from"] as? String, let b = p["to"] as? String else { return nil }
            let (x, y) = (a.trimmingCharacters(in: .whitespaces), b.trimmingCharacters(in: .whitespaces))
            return x.isEmpty || y.isEmpty || x == y ? nil : MeetingWordSuggestion(from: x, to: y, count: 0)
        }
        guard let first = pairs.first else {
            if !clean.contains(where: \.isWhitespace), clean.count <= 12, !Self.looksLikeSentence(clean) {
                openReplaceForm(from: clean)
                return true
            }
            message = "看不出要把什麼改成什麼。可以這樣打：「把貨客改成獲客」，或「貨客 → 獲客」。"
            return false
        }
        replaceAsk = MeetingReplaceAsk(phase: .loading, from: first.from, to: first.to, preview: nil, origin: .sentence,
                                       queue: Array(pairs.dropFirst()), position: 1, total: pairs.count)
        await loadPreview()
        return true
    }

    /// 像在下指令卻拆不出來（有「改」「換」「→」）：不要當成一個詞。
    static func looksLikeSentence(_ text: String) -> Bool {
        ["改", "換", "→", "->", "=>"].contains { text.contains($0) }
    }

    // MARK: 只重寫重點

    var resummarizingOpen: Bool { resummarizing != nil && resummarizing?.folder == openFolder }
    static let busyNotes = "重點正在重新整理，好了再改字。"

    /// 用現在的逐字稿重寫重點（不重新轉一次錄音、不重新分人）。在背景跑，進度在重點上方那一條。
    func resummarizeNotes() async {
        guard let folder = openFolder, resummarizing == nil else { return }
        // 跟「重新整理一次」同一套擋法：這場正在整理或還在錄，就不送
        switch reprocessState(folder) {
        case .processing: message = "這場正在整理，整理完再重新整理重點。"; return
        case .recording: message = "這場還在錄，錄完、整理好之後再重新整理重點。"; return
        case .queued, .alreadyQueued: break
        }
        await startResummarize(folder, why: nil)
    }

    /// 等重寫重點的上限：照這一場整理重點花的時間放寬（最少 10 分鐘、最多 30 分鐘）。
    static func resummarizeLimit(_ detail: MeetingDetail) -> Double {
        min(30 * 60, max(10 * 60, 5 * (detail.summarySeconds ?? 180)))
    }

    /// 引擎回錯時給人看的那句：正在錄另一場（code: recording）講白話，其他照引擎的句子。
    static func resummarizeError(_ result: MeetingCommandResult) -> String {
        if result.code == "recording" { return "正在錄另一場會議，錄完再重新整理重點。" }
        return result.error ?? "重點沒有重新整理成，原本的重點都還在，可以再按一次。"
    }

    /// kind：順便改這一場的種類（引擎 resummarize --kind，跟重點一起最後才寫、一起復原）。
    /// 明說改成「會議」才記下「種類是他自己定的」（kind_confirmed，交給引擎之前寫）。fromHint：從「這一場好像只有你在講」按的，錯誤寫在那一條上。
    /// 回傳有沒有開始。
    @discardableResult
    func startResummarize(_ folder: URL, why: String?, kind: MeetingKind? = nil, fromHint: Bool = false) async -> Bool {
        guard resummarizing == nil else { return false }
        let key = folder.lastPathComponent
        talkHintError[key] = nil
        let run0 = MeetingResummarizeRun(folder: folder, began: Date(), before: MeetingResummarizeRun.stamp(folder),
                                         logOffset: MeetingResummarizeRun.logSize(folder), why: why, fromHint: fromHint)
        resummarizing = run0
        working = true
        // 「種類是他自己定的」（kind_confirmed）只在明說改成「會議」時記，而且在交給引擎之前寫：
        // 引擎的復原快照與做完的指紋都包含 session.json，之後才寫會讓「復原」作廢；改成一個人講不用記
        //（種類是 talk 就不會再問；復原回會議時提示條本來就該回來）
        if kind == .meeting { _ = confirmKind(folder) }
        let result = await run(Self.command("resummarize", [folder.path], options: kind.map { ["--kind", $0.rawValue] } ?? []))
        working = false
        guard result.ok else {
            resummarizing = nil
            let text = Self.resummarizeError(result)
            if fromHint { talkHintError[key] = text } else { message = text }
            if kind != nil { await reloadDetail() }
            return false
        }
        if let kind { record("meeting_kind_changed", kind.rawValue) }
        undoSteps[key, default: []].append(UndoStep(action: "resummarize",
                                                    label: kind.map { "改成「\($0.title)」、重新整理重點" } ?? "重新整理重點"))
        if let why { show("\(why)，正在重寫重點") }
        let limit = detail.map(Self.resummarizeLimit) ?? 15 * 60
        Task { await watchResummarize(folder, interval: resummarizeInterval, limit: limit) }
        return true
    }

    /// 等重寫重點做完：看 process.json 的 resummarize.at 有沒有變；做完重讀、講改到幾段。
    /// 引擎的背景行程如果中途不見了（沒寫失敗、清單又回到可以按），過了 resummarizeGrace 連兩次看到就不等了。
    func watchResummarize(_ folder: URL, interval: Double = 1.5, limit: Double = 15 * 60) async {
        var lastList = Date.distantPast
        var idleSeen = 0
        while let run = resummarizing, run.folder == folder {
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            guard let now = resummarizing, now.folder == folder else { return }
            let (stamp, detailText, process) = await Task.detached {
                (MeetingResummarizeRun.stamp(folder), MeetingResummarizeRun.progress(folder, from: run.logOffset),
                 MeetingFiles.json(folder.appendingPathComponent("process.json")))
            }.value
            if stamp != nil && stamp != run.before {
                // 先更新清單再重讀這一場，都做完才清掉「正在重整」：中間畫面一直是整理中（按鈕「整理中…」、記錄頁開著、
                // 提示條不出來），不會先露出舊的那一份；清單如果還說「正在整理」（行程還沒放掉整理鎖），下一輪再看
                await refresh()
                guard resummarizing?.folder == folder else { return }
                if sessions.first(where: { $0.id == folder.lastPathComponent })?.status == .processing,
                   Date().timeIntervalSince(run.began) <= limit { continue }
                let info = process?["resummarize"] as? [String: Any]
                // 沒做成：引擎什麼都放回原本的樣子，回報在 resummarize.failed；這一步也不算（沒有東西可以復原）
                if let failed = info?["failed"] as? String {
                    if undoSteps[folder.lastPathComponent]?.last?.action == "resummarize" { undoSteps[folder.lastPathComponent]?.removeLast() }
                    resummarizeFailed(run, "重點沒有重新整理成：" + (failed.isEmpty ? "原本的重點都還在，可以再按一次。" : failed))
                } else {
                    show(Self.resummarizeDone(info), seconds: 6)
                }
                await reloadDetail()
                resummarizing = nil
                return
            }
            if process?["state"] as? String == "failed", Date().timeIntervalSince(run.began) > 2 {
                let text = ((process?["failure"] as? [String: Any])?["text"] as? String) ?? ""
                resummarizeFailed(run, "重點沒有重新整理成功。" + (text.isEmpty ? "逐字稿和你改的字都還在，可以再按一次。" : text))
                await refresh()
                await reloadDetail()
                resummarizing = nil
                return
            }
            // 清單說這場已經不在整理（引擎的行程不在了）：連兩次都這樣、重點也沒寫好，就當中途停了
            if Date().timeIntervalSince(run.began) > resummarizeGrace {
                if Date().timeIntervalSince(lastList) >= resummarizeRefresh { lastList = Date(); await refresh() }
                let status = sessions.first { $0.id == folder.lastPathComponent }?.status
                idleSeen = (status != nil && status != .processing) ? idleSeen + 1 : 0
                if idleSeen >= 2 {
                    if undoSteps[folder.lastPathComponent]?.last?.action == "resummarize" { undoSteps[folder.lastPathComponent]?.removeLast() }
                    resummarizeFailed(run, "重點沒有重新整理成：整理的程式中途停了，原本的重點都還在，可以再按一次。")
                    await reloadDetail()
                    resummarizing = nil
                    return
                }
            }
            if Date().timeIntervalSince(run.began) > limit {
                resummarizing = nil
                message = "重點整理太久沒有回應，已經不等了。可以稍後打開這一場看看。"
                return
            }
            if detailText != now.detail { resummarizing?.detail = detailText }
        }
    }

    /// 做不成：從提示條按的，錯誤寫在那一條上（提示條一定還在）；其他照舊跳上層的提示框。
    private func resummarizeFailed(_ run: MeetingResummarizeRun, _ text: String) {
        if run.fromHint { talkHintError[run.folder.lastPathComponent] = text } else { message = text }
    }

    static func resummarizeDone(_ info: [String: Any]?) -> String {
        let total = MeetingFiles.count(info?["blocks_total"]), redone = MeetingFiles.count(info?["blocks_redone"])
        guard total > 0 else { return "重點重新整理好了" }
        if redone >= total { return "重點重新整理好了：\(total) 段都重寫了" }
        return "重點重新整理好了：重寫了 \(redone) 段，其餘 \(total - redone) 段照舊"
    }

    // MARK: 一個人講的提示

    /// 「這一場好像只有你在講」那一條要不要出現：機器猜像一個人講、這一場還是「會議」、他沒說過「這是會議」。
    func showsTalkHint(_ detail: MeetingDetail) -> Bool {
        detail.looksLikeTalk && detail.sessionKind == .meeting && detail.processed && !detail.kindConfirmed && detail.allows("resummarize")
            && !talkHintDismissed.contains(detail.folder.lastPathComponent) && !resummarizingOpen
    }

    /// 按「這是會議」：這一場不再問（寫進 session.json 的 kind_confirmed，關掉 App 再開也記得）。
    func keepAsMeeting() async {
        guard let detail else { return }
        let folder = detail.folder
        talkHintDismissed.insert(folder.lastPathComponent)
        if !confirmKind(folder) { return }      // 寫不進去：這次開 App 內不再問，就好
        await reloadDetail()
    }

    /// 按「改成一個人講」：種類交給引擎跟重點一起寫（resummarize --kind talk），只重寫重點（不重新轉一次錄音）。
    /// 不記 kind_confirmed（種類改成 talk 就不會再問；復原回會議時提示條會回來）；做不成時提示條還在，錯誤寫在提示條上。
    func acceptTalkHint() async {
        guard let summary = openSummary, let detail, detail.folder.lastPathComponent == summary.id else { return }
        guard detail.allows("resummarize") else { return }   // 舊版整理工具：這一條本來就不會出現
        let key = summary.id
        if let why = Self.cannotChangeKind(nil, reprocessState(summary.folder)) { talkHintError[key] = why; return }
        await startResummarize(summary.folder, why: "改成「\(MeetingKind.talk.title)」了", kind: .talk, fromHint: true)
        await reloadDetail()
    }

    // MARK: 會議用詞與自動換字

    func loadTerms() async {
        let result = await run(Self.command("terms-show"))
        guard result.ok else { message = result.error; return }
        terms = MeetingTermsList(json: result.json)
    }

    /// 改用詞的指令都回最新的整份；成功就換上。
    @discardableResult
    private func termsCommand(_ arguments: [String]) async -> Bool {
        let result = await run(arguments)
        guard result.ok else { message = result.error; return false }
        if result.json["terms"] != nil || result.json["replacements"] != nil { terms = MeetingTermsList(json: result.json) }
        else { await loadTerms() }
        return true
    }

    func addTerm(_ text: String) async -> Bool {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return false }
        if terms?.terms.contains(clean) == true { show("「\(clean)」本來就在"); return true }
        return await termsCommand(Self.command("terms-add", [clean]))
    }

    func removeTerm(_ text: String) async {
        guard await termsCommand(Self.command("terms-remove", [text])) else { return }
        show("拿掉了「\(text)」", seconds: 6, action: { [weak self] in _ = await self?.addTerm(text) })
    }

    func addReplacement(from: String, to: String) async -> Bool {
        let (a, b) = (from.trimmingCharacters(in: .whitespacesAndNewlines), to.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !a.isEmpty, !b.isEmpty else { message = "左右兩邊都要有字"; return false }
        guard a != b else { message = "左右兩邊一樣，不用換"; return false }
        return await termsCommand(Self.command("replacement-add", [a, b]))
    }

    func removeReplacement(_ r: MeetingTermsList.Replacement) async {
        guard await termsCommand(Self.command("replacement-remove", [r.from])) else { return }
        show("拿掉了「\(r.from) → \(r.to)」", seconds: 6, action: { [weak self] in
            guard let self, await self.addReplacement(from: r.from, to: r.to) else { return }
            if !r.on { await self.toggleReplacement(r, on: false) }
        })
    }

    func toggleReplacement(_ r: MeetingTermsList.Replacement, on: Bool) async {
        if let i = terms?.replacements.firstIndex(where: { $0.from == r.from }) { terms?.replacements[i].on = on }   // 先換上
        if !(await termsCommand(Self.command("replacement-toggle", [on ? "on" : "off", r.from]))) {
            if let i = terms?.replacements.firstIndex(where: { $0.from == r.from }) { terms?.replacements[i].on = !on }
        }
    }

    /// 退回「全部取代」時，順便學起來的那一條也拿掉（只拿掉這次才加的）。失敗不吵：用詞頁看得到、可以自己拿掉。
    func forgetLearnedReplacement(_ from: String) async {
        let result = await run(Self.command("replacement-remove", [from]))
        if result.ok, result.json["terms"] != nil || result.json["replacements"] != nil { terms = MeetingTermsList(json: result.json) }
    }

    /// 「以後都不要提」那一組拿掉：之後又會提（引擎 not-remove，回整份用詞）。
    func notRemove(_ from: String, _ to: String) async {
        guard await termsCommand(Self.command("not-remove", [from, to])) else { return }
        show("之後又會提「\(from) → \(to)」")
    }

    func showTerms() { route = .terms; Task { await loadTerms() } }
}
