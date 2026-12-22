import SwiftUI

// 0.9.19 會議重點的新骨架：先講這一場在談什麼、說定的事、誰說要做什麼，再照議題收，最後是還沒談完的。
// 資料是引擎寫在 notes.json 的 outline（只加不改：舊的 overview、sections、actions 照舊寫）；契約見 journey/contract-1b 的 0919-* 樣本。
// 說定的事、誰說要做什麼「指到逐字稿的一句」：說話者不存，畫面照那一句現在的說話者查名字與顏色（改名、合併、逐句改人都自動跟著）。
// 這個檔裡每一顆按鈕的動作都經過 MeetingRecordPage.afterMenuCloses；不用 .disabled、.onTapGesture、.help（scripts/check_meeting_clicks.py）。

struct MeetingOutline: Equatable {
    struct Item: Identifiable, Equatable {
        enum Kind: String { case said, todo }
        let id: String
        let kind: Kind
        /// transcript.json segments 的位置（跟 MeetingLine.id 同一套）。
        let line: Int
        let start: Double
        let end: Double
        let source: String
        /// 那一句裡的一小段原話（逐字稿的字，引擎跟著逐字稿換）。
        let quote: String
        let topic: Int?
        /// 句子裡點名的人（todo.who.name）；nil＝說這句話的人自己。
        let named: String?
        /// 程式從原話找到的時間詞；找不到就沒有（不寫「未定」）。
        let when: String?
        var done: Bool
    }

    struct Topic: Identifiable, Equatable {
        let id: Int
        let title: String
        let start: Double?
        let end: Double?
        let points: [MeetingPoint]
        /// 原本每 3.5 分鐘的點（sections 攤平、不含「你記的」）與待辦候選（notes.actions）是哪幾條：從 0 數。
        let fromPoints: [Int]
        let fromActions: [Int]
    }

    struct Open: Identifiable, Equatable {
        let id: Int
        let text: String
        let at: Double?
    }

    let overview: String
    var said: [Item]
    var todo: [Item]
    let topics: [Topic]
    let open: [Open]

    func item(_ id: String) -> Item? { said.first { $0.id == id } ?? todo.first { $0.id == id } }

    /// notes.json 的 outline：ok 為真才有。指到的那一句不在、時間或聲音對不上的那一條不顯示（不當掉、不猜）。
    static func parse(_ raw: Any?, lines: [MeetingLine]) -> MeetingOutline? {
        guard let o = raw as? [String: Any], o["ok"] as? Bool == true else { return nil }
        let byId = Dictionary(lines.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func items(_ key: String, _ kind: Item.Kind) -> [Item] {
            var seen = Set<String>()
            return (o[key] as? [Any] ?? []).compactMap { any -> Item? in
                guard let r = any as? [String: Any], let id = r["id"] as? String, !id.isEmpty, !seen.contains(id),
                      let seg = (r["seg"] as? NSNumber)?.intValue, let start = MeetingFiles.number(r["start"]), let end = MeetingFiles.number(r["end"]),
                      start.isFinite, end.isFinite,
                      let quote = (r["quote"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !quote.isEmpty,
                      let line = byId[seg], abs(line.start - start) < 0.05, abs(line.end - end) < 0.05 else { return nil }
                let source = r["source"] as? String ?? line.source
                guard source == line.source else { return nil }
                seen.insert(id)
                let who = r["who"] as? [String: Any]
                let named = (who?["name"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                let when = (r["when"] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                return Item(id: id, kind: kind, line: seg, start: start, end: end, source: source, quote: quote,
                            topic: (r["topic"] as? NSNumber)?.intValue, named: kind == .todo ? named : nil,
                            when: kind == .todo ? when : nil, done: kind == .todo && r["done"] as? Bool == true)
            }
        }
        let topics: [Topic] = (o["topics"] as? [Any] ?? []).enumerated().compactMap { i, any in
            guard let t = any as? [String: Any] else { return nil }
            let points: [MeetingPoint] = (t["points"] as? [Any] ?? []).enumerated().compactMap { j, p in
                guard let p = p as? [String: Any], let text = p["text"] as? String,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return MeetingPoint(id: "o\(i)-\(j)", text: text, speaker: nil, start: MeetingFiles.number(p["at"]).flatMap { $0.isFinite ? $0 : nil })
            }
            let title = (t["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !points.isEmpty else { return nil }
            let from = t["from"] as? [String: Any] ?? [:]
            func ints(_ k: String) -> [Int] { (from[k] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue }.filter { $0 >= 0 } }
            return Topic(id: i, title: title, start: MeetingFiles.number(t["start"]), end: MeetingFiles.number(t["end"]),
                         points: points, fromPoints: ints("points"), fromActions: ints("actions"))
        }
        let open: [Open] = (o["open"] as? [Any] ?? []).enumerated().compactMap { i, any in
            guard let r = any as? [String: Any], let text = r["text"] as? String,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Open(id: i, text: text, at: MeetingFiles.number(r["at"]).flatMap { $0.isFinite ? $0 : nil })
        }
        return MeetingOutline(overview: (o["overview"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                              said: items("said", .said), todo: items("todo", .todo), topics: topics, open: open)
    }

    /// 「0:00–11:42」：議題的時間範圍；缺一頭就只寫有的那一頭。
    static func range(_ start: Double?, _ end: Double?) -> String {
        switch (start, end) {
        case let (a?, b?): return "\(MeetingFormat.clock(a))–\(MeetingFormat.clock(b))"
        case let (a?, nil): return MeetingFormat.clock(a)
        default: return ""
        }
    }
}

extension MeetingDetail {
    /// 照新的五區顯示：有 outline（ok）、不是一個人講、引擎沒說別的狀態。
    var showsOutline: Bool { outline != nil && sessionKind != .talk && (outlineState == nil || outlineState == "ok") }

    /// 重點區最上面那一行（舊的樣子才有）：舊版整理的、新的整理法這次沒做成。
    var outlineNote: String? {
        guard processed, sessionKind != .talk else { return nil }
        switch outlineState {
        case "old": return "這場的重點是舊版整理的"
        case "failed": return "新的整理法這次沒做成，先照原本的樣子顯示"
        default: return nil
        }
    }

    /// 那一條指到的那一句（現在的樣子）。
    func line(of item: MeetingOutline.Item) -> MeetingLine? { lines.first { $0.id == item.line } }

    /// 說這句話的人（照那一句現在的說話者）。
    func lineSpeaker(of item: MeetingOutline.Item) -> MeetingSpeaker? { speaker(line(of: item)?.speaker) }

    /// 這一條顯示的人：說定的事是說話的人；要做的事是句子裡點名的人，沒點名就是說話的人。沒有分出說話者時是 nil。
    func person(of item: MeetingOutline.Item) -> String? { item.named ?? lineSpeaker(of: item)?.display }

    /// 議題展開後的「原本的點」：照 from.points 對回 sections 攤平後的位置，照時間排；對不上的略過。
    func sourcePoints(_ topic: MeetingOutline.Topic) -> [MeetingPoint] {
        topic.fromPoints.compactMap { i in i < flatPoints.count ? flatPoints[i] : nil }
            .enumerated().sorted { a, b in
                switch (a.element.start, b.element.start) {
                case let (x?, y?): return x != y ? x < y : a.offset < b.offset
                case (nil, nil): return a.offset < b.offset
                case (_?, nil): return true
                case (nil, _?): return false
                }
            }.map(\.element)
    }

    /// 議題展開後的「原本的待辦候選」（notes.actions 的位置從 0 數；MeetingAction.id 從 1 數）。
    func sourceActions(_ topic: MeetingOutline.Topic) -> [MeetingAction] {
        topic.fromActions.compactMap { i in actions.first { $0.id == i + 1 } }
    }

    /// 拿掉、勾不能做時給人看的那一句：照引擎的原因。
    var outlineRefusal: String { reason ?? outlineWhy ?? "這場現在不能改這一條，可能正在整理，等一下再試。" }

    /// 逐字稿那邊的提示音那一句（0.9.18 speakers 的 system_sounds.skipped）。
    var systemSoundsNote: String? {
        systemSoundsSkipped > 0 ? "電腦那邊有 \(systemSoundsSkipped) 次相同的提示音，沒有轉成文字" : nil
    }
}

extension MeetingLibrary {
    /// 「拿掉這一條」：說定的事、誰說要做什麼都用這一個（引擎 outline-remove，可以復原）。
    func removeOutlineItem(_ id: String) async {
        guard let folder = openFolder, let detail, let item = detail.outline?.item(id) else { return }
        guard detail.allows("outline_remove") else { message = detail.outlineRefusal; return }
        guard !working else { return }
        let label = (item.kind == .said ? "拿掉說定的事" : "拿掉要做的事") + "「\(Self.short(item.quote))」"
        await change(Self.command("outline-remove", [folder.path, id]), action: "outline_remove", label: label)
    }

    /// 勾掉「誰說要做什麼」的一條（引擎 outline-check）：勾下去馬上有反應，失敗再換回來。
    func checkOutlineItem(_ id: String, done: Bool) async {
        guard let folder = openFolder, let detail, let i = detail.outline?.todo.firstIndex(where: { $0.id == id }) else { return }
        guard detail.allows("outline_check") else { message = detail.outlineRefusal; return }
        guard !working, detail.outline?.todo[i].done != done else { return }
        let text = detail.outline?.todo[i].quote ?? ""
        self.detail?.outline?.todo[i].done = done
        let label = (done ? "勾掉" : "取消勾") + "「\(Self.short(text))」"
        if await change(Self.command("outline-check", [folder.path, id, done ? "true" : "false"]), action: "outline_check", label: label) == nil {
            if self.detail?.folder == folder, let j = self.detail?.outline?.todo.firstIndex(where: { $0.id == id }) {
                self.detail?.outline?.todo[j].done = !done
            }
        }
    }
}

// MARK: - 畫面

/// 有 outline 的會議：重點區由上到下五區。前三區在第一屏。
struct MeetingOutlineNotes: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    let outline: MeetingOutline
    let player: MeetingPlayer
    let colors: (byId: [String: SpeakerColor], byName: [String: SpeakerColor])
    /// 出圖用：一打開就展開這幾個議題。
    var initiallyExpanded: Set<Int> = []
    @Environment(\.colorScheme) private var scheme
    @State private var hovered: String?
    @FocusState private var focused: String?
    @State private var expanded: Set<Int>?

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 18) {
            if !outline.overview.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    label("這一場在談什麼")
                    Text(outline.overview).font(.system(size: 13)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                label("說定的事")
                if outline.said.isEmpty {
                    Text(Self.emptySaid).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                ForEach(outline.said) { item in saidRow(item, c) }
            }
            VStack(alignment: .leading, spacing: 10) {
                label("誰說要做什麼")
                if outline.todo.isEmpty {
                    Text(Self.emptyTodo).font(.system(size: 13)).foregroundStyle(.secondary)
                }
                ForEach(outline.todo) { item in todoRow(item, c) }
            }
            if !outline.topics.isEmpty {
                VStack(alignment: .leading, spacing: 14) {
                    label("照議題")
                    ForEach(outline.topics) { topic in topicBlock(topic, c) }
                }
            }
            if !outline.open.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    label("還沒談完的")
                    ForEach(outline.open) { item in
                        playRow(at: item.at, c) {
                            Text(item.text).font(.system(size: 13)).lineSpacing(3)
                        }
                    }
                }
            }
        }
    }

    // MARK: 說定的事、誰說要做什麼

    private func ink(_ name: String?, item: MeetingOutline.Item) -> Color {
        if item.named == nil, let sp = detail.lineSpeaker(of: item) { return colors.byId[sp.id]?.ink ?? .secondary }
        if let name, let col = colors.byName[name] { return col.ink }
        return .secondary
    }

    private func dot(_ name: String?, item: MeetingOutline.Item) -> Color {
        if item.named == nil, let sp = detail.lineSpeaker(of: item) { return colors.byId[sp.id]?.fill ?? .gray }
        if let name, let col = colors.byName[name] { return col.fill }
        return Color.gray.opacity(0.6)
    }

    /// 「時間　說話者：原話」：整列點了從那一句聽。滑過去右邊出現「拿掉這一條」（右鍵選單也有）。
    private func saidRow(_ item: MeetingOutline.Item, _ c: MeetingColors) -> some View {
        let name = detail.person(of: item)
        let words = name.map { Text($0 + "：").fontWeight(.medium).foregroundColor(ink($0, item: item)) + Text(item.quote) } ?? Text(item.quote)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { listen(item.start) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    clock(item.start, c)
                    words.font(.system(size: 13)).lineSpacing(3).foregroundColor(c.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(MeetingFormat.clock(item.start))，\(name.map { $0 + "：" } ?? "")\(item.quote)")
            .accessibilityHint("從這一句開始聽")
            removeButton(item)
        }
        .contentShape(Rectangle())
        .onHover { inside in hover(item.id, inside) }
        .contextMenu { removeMenuItem(item) }
    }

    /// 勾選框＋那句原話（點了從那一句聽）；下面一行小字是人（帶顏色）與什麼時候（有才出現）。
    private func todoRow(_ item: MeetingOutline.Item, _ c: MeetingColors) -> some View {
        let name = detail.person(of: item)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            // 不能勾的時候（引擎的 can）：照樣是同一個框，按了不改、講原因
            Toggle("", isOn: Binding(get: { item.done }, set: { value in
                MeetingRecordPage.afterMenuCloses { await library.checkOutlineItem(item.id, done: value) }
            }))
            .toggleStyle(.checkbox).labelsHidden()
            .accessibilityLabel("\(name.map { $0 + "：" } ?? "")\(item.quote)")
            VStack(alignment: .leading, spacing: 3) {
                Button { listen(item.start) } label: {
                    Text(item.quote).font(.system(size: 13)).lineSpacing(2).strikethrough(item.done, color: .secondary)
                        .foregroundStyle(item.done ? Color.secondary : c.text)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("從這一句開始聽")
                HStack(spacing: 10) {
                    if let name {
                        HStack(spacing: 5) {
                            Circle().fill(dot(name, item: item)).frame(width: 7, height: 7)
                            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(ink(name, item: item))
                        }
                    }
                    if let when = item.when {
                        Text(when).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Text(MeetingFormat.clock(item.start)).font(.system(size: 11).monospacedDigit()).foregroundStyle(c.faint)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            removeButton(item)
        }
        .contentShape(Rectangle())
        .onHover { inside in hover(item.id, inside) }
        .contextMenu { removeMenuItem(item) }
    }

    /// 滑過去或鍵盤停在它上面才看得到（只換透明度，元件一直在）；不能拿掉時按了講原因。
    private func removeButton(_ item: MeetingOutline.Item) -> some View {
        Button { MeetingRecordPage.afterMenuCloses { await library.removeOutlineItem(item.id) } } label: {
            Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 20, height: 20)
                .foregroundStyle(.secondary).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("拿掉這一條：\(item.quote)")
        .focused($focused, equals: item.id)
        .opacity(Self.removeShows(item.id, hovered: hovered, focused: focused) ? 1 : 0)
    }

    /// 叉叉什麼時候看得到：滑鼠滑過那一列，或鍵盤（Tab）停在叉叉上。
    static func removeShows(_ id: String, hovered: String?, focused: String?) -> Bool {
        hovered == id || focused == id
    }

    private func removeMenuItem(_ item: MeetingOutline.Item) -> some View {
        Button("拿掉這一條") { MeetingRecordPage.afterMenuCloses { await library.removeOutlineItem(item.id) } }
    }

    private func hover(_ id: String, _ inside: Bool) {
        if inside { hovered = id } else if hovered == id { hovered = nil }
    }

    // MARK: 議題

    private func topicBlock(_ topic: MeetingOutline.Topic, _ c: MeetingColors) -> some View {
        let open = (expanded ?? initiallyExpanded).contains(topic.id)
        let points = detail.sourcePoints(topic), actions = detail.sourceActions(topic)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(topic.title).font(.system(size: 13, weight: .semibold)).fixedSize(horizontal: false, vertical: true)
                Text(MeetingOutline.range(topic.start, topic.end)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            ForEach(topic.points) { point in
                playRow(at: point.start, c) {
                    Text(point.text).font(.system(size: 13)).lineSpacing(3)
                }
            }
            if !points.isEmpty || !actions.isEmpty {
                // 同一顆按鈕：展開、收起只轉箭頭，內容接在下面
                Button {
                    MeetingRecordPage.afterMenuCloses {
                        var set = expanded ?? initiallyExpanded
                        if set.contains(topic.id) { set.remove(topic.id) } else { set.insert(topic.id) }
                        expanded = set
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Text(Self.sourceLabel(points: points.count, actions: actions.count)).font(.system(size: 12))
                    }
                    .foregroundStyle(.secondary).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel((open ? "收起" : "展開") + Self.sourceLabel(points: points.count, actions: actions.count))
                .padding(.top, 2)
                if open {
                    // 只能看：原本的待辦候選在這裡不給勾、不給「這不是待辦」（勾法只有上面一套）
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(points) { point in
                            playRow(at: point.start, c) {
                                Text(point.text).font(.system(size: 12)).lineSpacing(3).foregroundStyle(.secondary)
                            }
                        }
                        if !actions.isEmpty {
                            Text("原本的待辦候選").font(.system(size: 11)).foregroundStyle(c.faint).padding(.top, points.isEmpty ? 0 : 4)
                            ForEach(actions) { action in
                                playRow(at: action.start, c) {
                                    Text(action.text).font(.system(size: 12)).lineSpacing(3).foregroundStyle(.secondary)
                                        .strikethrough(action.done, color: .secondary)
                                }
                            }
                        }
                    }
                    .padding(.leading, 13)
                    .overlay(alignment: .leading) { Rectangle().fill(c.line).frame(width: 1).padding(.leading, 4) }
                }
            }
        }
    }

    /// 空的時候：機器沒抓到不等於沒有人說，所以寫「沒有抓到」（統籌 2026-11-29；引擎的 md 用同樣的字）。
    static let emptySaid = "沒有抓到明確說定的事"
    static let emptyTodo = "沒有抓到明確有人接下的事"

    static func sourceLabel(points: Int, actions: Int) -> String {
        switch (points, actions) {
        case (_, 0): return "這段原本的 \(points) 點"
        case (0, _): return "這段原本的 \(actions) 條待辦候選"
        default: return "這段原本的 \(points) 點與 \(actions) 條待辦候選"
        }
    }

    // MARK: 共用

    /// 一列：時間＋內容，整列點了從那個時間聽；沒有時間的只顯示內容（不能點）。
    @ViewBuilder private func playRow<Content: View>(at: Double?, _ c: MeetingColors, @ViewBuilder _ content: () -> Content) -> some View {
        if let at {
            Button { listen(at) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    clock(at, c)
                    content().fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("從 \(MeetingFormat.clock(at)) 開始聽")
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Color.clear.frame(width: 44, height: 1)
                content().fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func clock(_ t: Double, _ c: MeetingColors) -> some View {
        Text(MeetingFormat.clock(t)).font(.system(size: 11).monospacedDigit()).foregroundStyle(c.green)
            .frame(width: 44, alignment: .leading)
    }

    private func listen(_ t: Double) {
        MeetingRecordPage.afterMenuCloses { player.seek(to: t) }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
    }
}

/// 舊的樣子上面那一行：「這場的重點是舊版整理的」或「新的整理法這次沒做成」＋「重新整理重點」。安靜、不跳出來。
/// 逐字稿改過的那一條（NotesStaleBar）同時出現時只留這句話，按鈕用那一條的（不放兩顆一樣的）。
/// 按了之後同一顆按鈕只換字（整理中…），不消失、不被那一條換掉。
struct MeetingOutlineNoteLine: View {
    @ObservedObject var library: MeetingLibrary
    let text: String
    let detail: MeetingDetail
    var showsButton = true

    var body: some View {
        let running = library.resummarizingOpen
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if showsButton && detail.allows("resummarize") {
                Button(running ? "整理中…" : "重新整理重點") {
                    MeetingRecordPage.afterMenuCloses {
                        guard !library.resummarizingOpen else { return }
                        await library.resummarizeNotes()
                    }
                }
                .controlSize(.small)
                .opacity(running ? 0.55 : 1)
                .accessibilityHint(running ? "正在整理，好了重點會自己換上" : "照新的整理法重寫重點，\(detail.resummarizeEstimate)，不會重新轉一次錄音")
                if running {
                    Text(library.resummarizing?.detail ?? "剛開始，好了會自己換上").font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
