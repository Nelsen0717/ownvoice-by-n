import AppKit
import SwiftUI

// 修字與學詞的畫面：可能聽錯的詞＋「要改什麼？」、一個人講的提示、重點上方的「重新整理重點」、確認卡、會議用詞頁、改這句用的輸入框。
// 視覺照記錄頁：白底、細線、深綠只用在字上；不用 emoji、不用有色左邊條。
// 會議畫面的規矩（scripts/swift-tests.sh 會擋）：不用系統的提示文字（help 修飾）；這個檔不用停用修飾（disabled）——被點的元件不能在同一個動作裡停用、
// 消失或被換掉。每一顆按鈕的動作都延到這次點擊處理完才做（MeetingRecordPage.afterMenuCloses）；
// 做不了的時候按鈕照樣在、字換掉、按了什麼都不做。例外寫在 scripts/meeting_click_rules.txt（附理由）。

// MARK: - 輸入框（注音組字中的 Enter 是選字，不是送出）

/// 單行的文字輸入（不換行、貼上的換行變空白）。Enter 送出、Esc 取消；正在組字（有 marked text）時，Enter／Esc 都交給輸入法。
final class CommitTextView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancel: (() -> Void)?
    var placeholder = ""

    /// 組字中（注音還沒選字）：Enter 不送出。輸入法通常自己吃掉 Enter；萬一傳下來，這裡再擋一次。
    override func insertNewline(_ sender: Any?) {
        if hasMarkedText() { return }
        onCommit?()
    }
    override func insertNewlineIgnoringFieldEditor(_ sender: Any?) { insertNewline(sender) }
    override func insertLineBreak(_ sender: Any?) { insertNewline(sender) }
    override func insertTab(_ sender: Any?) { window?.selectNextKeyView(sender) }
    override func insertBacktab(_ sender: Any?) { window?.selectPreviousKeyView(sender) }
    override func cancelOperation(_ sender: Any?) {
        if hasMarkedText() { unmarkText(); return }
        onCancel?()
    }

    override func didChangeText() {
        // 只要一行：貼上來的換行換成空白（組字中不動）
        if !hasMarkedText(), string.contains(where: \.isNewline) {
            let ranges = selectedRanges
            string = string.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            selectedRanges = ranges.map { r in
                let v = r.rangeValue
                return NSValue(range: NSRange(location: min(v.location, (string as NSString).length), length: 0))
            }
        }
        super.didChangeText()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText(), !placeholder.isEmpty, let font else { return }
        let origin = NSPoint(x: textContainerOrigin.x + (textContainer?.lineFragmentPadding ?? 0), y: textContainerOrigin.y)
        (placeholder as NSString).draw(at: origin, withAttributes: [.font: font, .foregroundColor: NSColor.placeholderTextColor])
    }

    /// 給定寬度時要多高（會換行，句子長就變高）。
    func height(forWidth width: CGFloat) -> CGFloat {
        let font = self.font ?? .systemFont(ofSize: 13)
        let inset = textContainerInset
        let pad = (textContainer?.lineFragmentPadding ?? 5) * 2
        let usable = max(10, width - inset.width * 2 - pad)
        let sample = string.isEmpty ? "國" : string
        let rect = (sample as NSString).boundingRect(with: NSSize(width: usable, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
        let line = NSLayoutManager().defaultLineHeight(for: font)
        return ceil(max(rect.height, line)) + inset.height * 2
    }

    static func make(size: CGFloat) -> CommitTextView {
        let view = CommitTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .systemFont(ofSize: size)
        view.textColor = .labelColor
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.textContainerInset = NSSize(width: 2, height: 3)
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.heightTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        return view
    }
}

struct CommitTextRepresentable: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var size: CGFloat
    var autoFocus: Bool
    var onCommit: () -> Void
    var onCancel: (() -> Void)?
    var onSelection: ((String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> CommitTextView {
        let view = CommitTextView.make(size: size)
        view.string = text
        view.placeholder = placeholder
        view.delegate = context.coordinator
        view.setAccessibilityLabel(placeholder.isEmpty ? "輸入" : placeholder)
        if autoFocus {
            DispatchQueue.main.async {
                guard let window = view.window else { return }
                window.makeFirstResponder(view)
                view.setSelectedRange(NSRange(location: (view.string as NSString).length, length: 0))
            }
        }
        return view
    }

    func updateNSView(_ view: CommitTextView, context: Context) {
        context.coordinator.parent = self
        view.placeholder = placeholder
        view.onCommit = { onCommit() }
        view.onCancel = onCancel
        // 組字中不從外面蓋掉（會把注音弄丟）
        if view.string != text && !view.hasMarkedText() {
            view.string = text
            view.invalidateIntrinsicContentSize()
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CommitTextView, context: Context) -> CGSize? {
        let width = max(40, (proposal.width.map { $0.isFinite ? $0 : 240 }) ?? 240)
        return CGSize(width: width, height: nsView.height(forWidth: width))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CommitTextRepresentable
        init(_ parent: CommitTextRepresentable) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? CommitTextView else { return }
            if parent.text != view.string { parent.text = view.string }
        }
        func textViewDidChangeSelection(_ notification: Notification) {
            guard let view = notification.object as? CommitTextView, let report = parent.onSelection else { return }
            let range = view.selectedRange()
            let ns = view.string as NSString
            guard range.location != NSNotFound, NSMaxRange(range) <= ns.length else { report(""); return }
            report(ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
}

/// 帶細框的輸入框。
struct CommitField: View {
    @Binding var text: String
    var placeholder: String = ""
    var size: CGFloat = 13
    var autoFocus = false
    /// 正在改的東西（改這句、改標題）用深綠框，一般輸入用細灰框。
    var emphasized = false
    var onCommit: () -> Void
    var onCancel: (() -> Void)? = nil
    var onSelection: ((String) -> Void)? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = MeetingColors(scheme)
        CommitTextRepresentable(text: $text, placeholder: placeholder, size: size, autoFocus: autoFocus,
                                onCommit: onCommit, onCancel: onCancel, onSelection: onSelection)
            .padding(.horizontal, 4).padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 6).fill(c.page))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(emphasized ? c.green.opacity(0.6) : c.text.opacity(0.18), lineWidth: 1))
    }
}

// MARK: - 可能聽錯的詞＋「要改什麼？」

/// 記錄頁上方：這一場可能聽錯的詞（按一個就從它開始一個一個看，每個都先列出每一處）、「要改什麼？」、「全部取代…」。
/// 這一區不在捲動區裡：詞再多也只佔固定的高度（最多兩排，其餘收在「還有 N 個」；展開的那一塊限高、可以捲），
/// 不然視窗量最小尺寸時會被撐高，矮的視窗裡逐字稿會被擠到看不見。
struct WordFixBar: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    /// 出圖用：先打好的字。
    var initialAsk = ""
    @Environment(\.colorScheme) private var scheme
    @State private var ask = ""
    @State private var expanded = false
    @State private var seeded = false
    /// 出圖用：英文詞那一排一開始就打開。
    var spotInitiallyOpen = false
    @State private var spotOpen = false
    @State private var spotAll = false
    /// 兩排詞實際有多寬（量出來的；還沒量到先用 520）。
    @State private var chipsWidth: CGFloat = 520
    @State private var spotWidth: CGFloat = 520

    /// 一排的高度與排距（跟 WrapRow 的 lineSpacing 一致）。
    static let rowHeight: CGFloat = 24
    static let lineGap: CGFloat = 6
    /// 展開全部時那一塊最高多少（再多就在裡面捲）。
    static let expandedMax: CGFloat = 96
    /// 「還有 N 個」那顆按鈕大約多寬（最後一排要留給它）。
    static let moreWidth: CGFloat = 76

    static func spotWidth(_ w: MeetingSpotWord) -> CGFloat {
        let t = min(220, (w.text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width)
        let n = ("\(w.count)" as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)]).width
        return ceil(t + 4 + n + 16 + 2)
    }

    static func suggestionWidth(_ s: MeetingWordSuggestion) -> CGFloat {
        let f = NSFont.systemFont(ofSize: 12)
        let a = min(150, (s.from as NSString).size(withAttributes: [.font: f]).width)
        let b = min(150, (s.to as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width)
        let n = s.count > 0 ? ("\(s.count)" as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)]).width + 5 : 0
        return ceil(a + 5 + 9 + 5 + b + n + 20 + 2)
    }

    /// 照寬度一個一個排：要幾排。
    static func rowsNeeded(_ widths: [CGFloat], width: CGFloat, spacing: CGFloat) -> Int {
        var rows = widths.isEmpty ? 0 : 1, x: CGFloat = 0
        for w in widths {
            let need = x == 0 ? w : x + spacing + w
            if need > width && x > 0 { rows += 1; x = w } else { x = need }
        }
        return rows
    }

    /// rows 排放得下前幾個（放不完時最後一排要留位置給「還有 N 個」）。
    static func fitting(widths: [CGFloat], width: CGFloat, rows: Int, spacing: CGFloat) -> Int {
        guard rowsNeeded(widths, width: width, spacing: spacing) > rows else { return widths.count }
        var n = 0
        for i in 1...widths.count {
            if rowsNeeded(Array(widths.prefix(i)) + [moreWidth], width: width, spacing: spacing) <= rows { n = i } else { break }
        }
        return max(1, n)
    }

    static func fitting(_ words: [MeetingSpotWord], width: CGFloat, rows: Int) -> Int {
        fitting(widths: words.map(spotWidth), width: width, rows: rows, spacing: 6)
    }

    /// 幾排的高度。
    static func height(rows: Int) -> CGFloat { rows <= 0 ? 0 : CGFloat(rows) * rowHeight + CGFloat(rows - 1) * lineGap }

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 8) {
            if !library.wordSuggestions.isEmpty {
                suggestionsRow(c)
            }
            if !library.spotWords.isEmpty {
                spotRow(c)
            }
            HStack(spacing: 8) {
                Text("要改什麼？").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize()
                CommitField(text: $ask, placeholder: "例如：把貨客都改成獲客", size: 13, onCommit: submit)
                    .frame(maxWidth: 300)
                Button("全部取代…") { MeetingRecordPage.afterMenuCloses { library.openReplaceForm() } }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green).fixedSize()
                Spacer(minLength: 0)
            }
        }
        .onAppear { if !seeded { ask = initialAsk; spotOpen = spotInitiallyOpen; seeded = true } }
    }

    /// 量這一塊有多寬（放在背景，不影響排版）。
    private func measure(_ value: Binding<CGFloat>) -> some View {
        GeometryReader { g in
            Color.clear
                .onAppear { if abs(value.wrappedValue - g.size.width) > 1 { value.wrappedValue = g.size.width } }
                .onChange(of: g.size.width) { _, w in if abs(value.wrappedValue - w) > 1 { value.wrappedValue = w } }
        }
    }

    /// 「可能聽錯的詞」：收起來最多兩排、其餘收在「還有 N 個」；展開的那一塊限高可以捲。
    private func suggestionsRow(_ c: MeetingColors) -> some View {
        let all = library.wordSuggestions
        let widths = all.map(Self.suggestionWidth)
        let fit = min(Self.fitting(widths: widths, width: chipsWidth, rows: 2, spacing: 8), all.count)
        let shown = expanded ? all : Array(all.prefix(fit))
        let more = all.count > fit
        let rows = Self.rowsNeeded(shown.map(Self.suggestionWidth) + (more ? [Self.moreWidth] : []), width: chipsWidth, spacing: 8)
        let natural = Self.height(rows: rows)
        return HStack(alignment: .top, spacing: 10) {
            Text("可能聽錯的詞").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize().padding(.top, 4)
            ScrollView(.vertical) {
                WrapRow(spacing: 8, lineSpacing: Self.lineGap) {
                    ForEach(shown) { s in chip(s, c) }
                    if more {
                        Button(expanded ? "收起" : "還有 \(all.count - fit) 個") { MeetingRecordPage.afterMenuCloses { expanded.toggle() } }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                            .padding(.vertical, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDisabled(!expanded || natural <= Self.expandedMax)
            .scrollIndicators(expanded ? .automatic : .hidden)
            .frame(height: expanded ? min(natural, Self.expandedMax) : min(natural, Self.height(rows: 2)), alignment: .top)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(measure($chipsWidth))
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("這一場可能聽錯的詞，按一個會先列出每一處給你確認")
    }

    /// 「這一場出現的英文詞」：收起來時一行；打開最多兩排、其餘「還有 N 個」再展開（展開的那一塊限高可以捲）。
    /// 按一個打開全部取代、要改的字填好、游標在「改成」。
    private func spotRow(_ c: MeetingColors) -> some View {
        let words = library.spotWords
        let english = words.allSatisfy { $0.lang == "en" }
        let fit = min(Self.fitting(words, width: spotWidth, rows: 2), words.count)
        let shown = spotAll ? words : Array(words.prefix(fit))
        let more = words.count > fit
        let rows = Self.rowsNeeded(shown.map(Self.spotWidth) + (more ? [Self.moreWidth] : []), width: spotWidth, spacing: 6)
        let natural = Self.height(rows: rows)
        return HStack(alignment: .top, spacing: 10) {
            Button {
                MeetingRecordPage.afterMenuCloses { spotOpen.toggle(); if !spotOpen { spotAll = false } }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(spotOpen ? 90 : 0))
                    Text("這一場出現的\(english ? "英文詞" : "詞")（\(words.count)）")
                }
                .font(.system(size: 12)).foregroundStyle(.secondary).contentShape(Rectangle())
            }
            .buttonStyle(.plain).fixedSize().padding(.top, 3)
            .accessibilityLabel("這一場出現的\(english ? "英文詞" : "詞")，共 \(words.count) 個，\(spotOpen ? "收起來" : "打開來看")")
            // 打開與收起是同一塊（只換內容與高度），旁邊那顆按鈕不會被換掉
            ZStack(alignment: .topLeading) {
                Text(words.prefix(4).map { "\($0.text) \($0.count)" }.joined(separator: "、") + (words.count > 4 ? "…" : ""))
                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(c.faint).lineLimit(1)
                    .padding(.top, 3)
                    .opacity(spotOpen ? 0 : 1).accessibilityHidden(spotOpen)
                if spotOpen {
                    ScrollView(.vertical) {
                        WrapRow(spacing: 6, lineSpacing: Self.lineGap) {
                            ForEach(shown) { w in spotChip(w, c) }
                            if more {
                                Button(spotAll ? "收起" : "還有 \(words.count - fit) 個") { MeetingRecordPage.afterMenuCloses { spotAll.toggle() } }
                                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green).padding(.vertical, 3)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .scrollDisabled(!spotAll || natural <= Self.expandedMax)
                    .scrollIndicators(spotAll ? .automatic : .hidden)
                    .frame(height: spotAll ? min(natural, Self.expandedMax) : min(natural, Self.height(rows: 2)), alignment: .top)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(measure($spotWidth))
        }
    }

    private func spotChip(_ w: MeetingSpotWord, _ c: MeetingColors) -> some View {
        Button { MeetingRecordPage.afterMenuCloses { library.openReplaceForm(from: w.text) } } label: {
            HStack(spacing: 4) {
                Text(w.text).font(.system(size: 12, weight: .medium)).truncationMode(.middle).frame(maxWidth: 220)
                    .fixedSize(horizontal: w.text.count <= 20, vertical: false)
                Text("\(w.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 3)
            .overlay(Capsule().strokeBorder(c.line, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("「\(w.text)」出現 \(w.count) 次，按了可以全部改成別的寫法")
    }

    /// 「貨客 → 獲客　8」：按了從這個開始一個一個看；右鍵可以不再提。
    private func chip(_ s: MeetingWordSuggestion, _ c: MeetingColors) -> some View {
        Button { MeetingRecordPage.afterMenuCloses { await library.reviewSuggestions(startingAt: s) } } label: {
            HStack(spacing: 5) {
                // 很長的字（沒有空白的英文產品名）從中間省略，不把整排撐出畫面
                Text(s.from).foregroundStyle(c.text.opacity(0.62)).truncationMode(.middle).frame(maxWidth: 150).fixedSize(horizontal: s.from.count <= 12, vertical: false)
                Image(systemName: "arrow.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                Text(s.to).fontWeight(.medium).truncationMode(.middle).frame(maxWidth: 150).fixedSize(horizontal: s.to.count <= 12, vertical: false)
                if s.count > 0 {
                    Text("\(s.count)").font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12))
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(Capsule().fill(c.track))
            .overlay(Capsule().strokeBorder(c.line, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("「\(s.from)」可能是「\(s.to)」，這一場有 \(s.count) 處，按了先列出每一處")
        .contextMenu {
            if !s.why.isEmpty { Text(s.why) }
            Button("這一場不用提") { MeetingRecordPage.afterMenuCloses { await library.dismissWordSuggestion(s, always: false) } }
            Button("以後都不要提") { MeetingRecordPage.afterMenuCloses { await library.dismissWordSuggestion(s, always: true) } }
        }
    }

    private func submit() {
        let text = ask
        MeetingRecordPage.afterMenuCloses { if await library.askFix(text) { ask = "" } }
    }
}

// MARK: - 一個人講的提示

/// 「這一場好像只有你在講」：記錄頁最上面（他錄音時多半沒看到種類選項，這裡是他改成一個人講的主要入口）。
/// 機器猜的，由他按：〔改成一個人講〕改種類、只重寫重點；〔這是會議〕這一場以後不再問。
struct TalkHintBar: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    @Environment(\.colorScheme) private var scheme

    static func explain(_ detail: MeetingDetail) -> String {
        "改成「一個人講」就不列要做的事，重點會重新整理（\(detail.resummarizeEstimate)，不用重新轉一次錄音）。"
    }

    var body: some View {
        let c = MeetingColors(scheme)
        // 不用 ViewThatFits：量直排那一版時字會被量成極窄、整頁的理想高度跟著暴增（出圖時頁面被撐高）。窄的時候字自己換行。
        HStack(alignment: .center, spacing: 14) {
            words.frame(maxWidth: .infinity, alignment: .leading)
            buttons
        }
        .foregroundStyle(c.askText)
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(c.askBackground))
        .accessibilityElement(children: .contain)
    }

    private var words: some View {
        let error = library.talkHintError[detail.folder.lastPathComponent]
        return VStack(alignment: .leading, spacing: 3) {
            Text("這一場好像只有你在講。").font(.system(size: 14, weight: .semibold))
            // 不加 fixedSize(vertical)：記錄頁上方不在捲動區裡，視窗量最小尺寸時字會被量成一字一行、把整個視窗的最小高度撐高
            Text([detail.talkHintWhy.map { $0.hasSuffix("。") ? $0 : $0 + "。" }, Self.explain(detail)].compactMap { $0 }.joined())
                .font(.system(size: 13)).lineLimit(4)
            // 按了沒做成：寫在這一條上（這一條還在，可以再按）
            if let error {
                Text("沒有改成：\(error)").font(.system(size: 12, weight: .medium)).lineLimit(3)
            }
        }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button("改成一個人講") { MeetingRecordPage.afterMenuCloses { await library.acceptTalkHint() } }
                .buttonStyle(.borderedProminent)
            Button("這是會議") { MeetingRecordPage.afterMenuCloses { await library.keepAsMeeting() } }
        }
        .fixedSize()
    }
}

// MARK: - 重點上方：用新的字重新整理重點

struct NotesStaleBar: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    @Environment(\.colorScheme) private var scheme

    static func headline(_ detail: MeetingDetail, running: Bool) -> String {
        if running { return "正在用新的字重新整理重點" }
        let n = detail.editsSinceSummary
        let edits = n > 0 ? "逐字稿改了 \(n) 處" : "逐字稿改過了"
        // 只用「全部取代」改的：重點裡一樣的字已經一起換了（引擎不算 stale），只是重點沒照新的逐字稿重寫
        if !detail.notesStale { return "\(edits)，重點裡一樣的字已經跟著換了。想讓重點照新的逐字稿重寫，可以重新整理。" }
        return "\(edits)，重點還是照舊的字寫的。"
    }

    var body: some View {
        let c = MeetingColors(scheme)
        let running = library.resummarizingOpen
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.headline(detail, running: running)).font(.system(size: 13, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                // 同一顆按鈕：整理中只換字、按了什麼都不做
                Button(running ? "整理中…" : "重新整理重點") {
                    MeetingRecordPage.afterMenuCloses {
                        guard !library.resummarizingOpen else { return }
                        await library.resummarizeNotes()
                    }
                }
                .controlSize(.small)
                .opacity(running ? 0.55 : 1)
                .accessibilityHint(running ? "正在整理，好了重點會自己換上" : "用改過的字重寫重點，不會重新轉一次錄音")
                Text(running ? (library.resummarizing?.detail ?? "剛開始，好了會自己換上")
                             : "\(detail.resummarizeEstimate)，不會重新轉一次錄音")
                    .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                ProgressView().controlSize(.small).scaleEffect(0.8).opacity(running ? 1 : 0).accessibilityHidden(!running)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(c.page))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(c.text.opacity(0.14), lineWidth: 1))
    }
}

// MARK: - 確認卡

/// 一張卡從頭用到尾：打字（要把什麼改成什麼）→ 列出每一處（可以逐處取消）→ 改 → 接下一個。
/// 主按鈕永遠是同一顆，只換字；做不了的時候按了什麼都不做。
struct ReplaceSheet: View {
    @ObservedObject var library: MeetingLibrary
    let player: MeetingPlayer?
    /// 出圖用：不跟著 library（library 沒開卡片時也畫得出來）。
    var preview: MeetingReplaceAsk? = nil
    @Environment(\.colorScheme) private var scheme
    @State private var from = ""
    @State private var to = ""

    private var ask: MeetingReplaceAsk {
        preview ?? library.replaceAsk ?? MeetingReplaceAsk(phase: .form, from: "", to: "", preview: nil)
    }

    var body: some View {
        let c = MeetingColors(scheme)
        let ask = self.ask
        VStack(alignment: .leading, spacing: 12) {
            if ask.total > 1 || ask.lastDone != nil {
                HStack(spacing: 10) {
                    if ask.total > 1 {
                        Text("\(ask.origin == .suggestions ? "可能聽錯的詞" : "要改的")　第 \(ask.position)／\(ask.total) 個")
                            .font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    }
                    if let done = ask.lastDone {
                        Text(done).font(.system(size: 12)).foregroundStyle(c.green).lineLimit(1)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(Self.title(ask)).font(.system(size: 16, weight: .semibold)).lineLimit(2)
                if let why = ask.why, ask.phase != .form {
                    Text("為什麼提這個：\(why)").font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            fields(ask, c)
            content(ask, c)
            footer(ask, c)
        }
        .padding(22)
        .frame(width: 560)
        .background(c.page)
        .onAppear { from = ask.from; to = ask.to }
        .onChange(of: library.replaceAsk?.from) { _, value in if let value, value != from { from = value } }
        .onChange(of: library.replaceAsk?.to) { _, value in if let value, value != to { to = value } }
        // Esc：輸入框自己處理（組字中只取消組字）；焦點不在輸入框時才從這裡關卡片。
        // 不用 keyboardShortcut(.cancelAction)：按鍵捷徑會比輸入法先拿到 Esc，組字中按 Esc 會把整張卡關掉。
        .onExitCommand { close() }
    }

    static func title(_ ask: MeetingReplaceAsk) -> String {
        switch ask.phase {
        case .form: return "全部取代"
        default:
            let a = ask.cleanFrom, b = ask.cleanTo
            return a.isEmpty ? "全部取代" : "把「\(a)」改成「\(b)」"
        }
    }

    /// 要改的字與改成的字：兩格一直都可以改（同一組輸入框，不隨步驟換掉）。
    /// 已經列出清單後改了字：停 0.3 秒就用新的字重新找（資料層），找好之前主按鈕不改。
    @ViewBuilder private func fields(_ ask: MeetingReplaceAsk, _ c: MeetingColors) -> some View {
        HStack(spacing: 8) {
            Text("把").font(.system(size: 13)).foregroundStyle(.secondary).fixedSize()
            CommitField(text: Binding(get: { from }, set: { from = $0; if preview == nil { library.editReplaceText(from: $0) } }),
                        placeholder: "聽錯的字", autoFocus: ask.cleanFrom.isEmpty, onCommit: primary, onCancel: close)
                .frame(width: 170)
            Text("全部改成").font(.system(size: 13)).foregroundStyle(.secondary).fixedSize()
            CommitField(text: Binding(get: { to }, set: { to = $0; if preview == nil { library.editReplaceText(to: $0) } }),
                        placeholder: "正確的寫法", autoFocus: !ask.cleanFrom.isEmpty && ask.phase == .form, onCommit: primary, onCancel: close)
                .frame(width: 170)
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder private func content(_ ask: MeetingReplaceAsk, _ c: MeetingColors) -> some View {
        switch ask.phase {
        case .form:
            Text("只會改一模一樣的字。改之前會先列出每一處給你看，不想改的可以取消勾。")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在找這一場的每一處…").font(.system(size: 12)).foregroundStyle(.secondary)
            }.frame(height: 60, alignment: .leading)
        case .failed(let why):
            Text(why).font(.system(size: 13)).foregroundStyle(c.askText).fixedSize(horizontal: false, vertical: true)
        case .card:
            if let p = ask.preview { hits(p, ask, c) }
        }
    }

    @ViewBuilder private func hits(_ p: MeetingReplacePreview, _ ask: MeetingReplaceAsk, _ c: MeetingColors) -> some View {
        let all = p.ordered
        HStack(alignment: .firstTextBaseline) {
            Text(Self.countLine(p, chosen: ask.chosen)).font(.system(size: 13))
            Spacer()
            Button(ask.skipped.isEmpty ? "全部不勾" : "全部勾") {
                guard preview == nil else { return }
                MeetingRecordPage.afterMenuCloses {
                    if library.replaceAsk?.skipped.isEmpty == true { library.replaceAsk?.skipped = Set(p.hits.map(\.id)) }
                    else { library.replaceAsk?.skipped = [] }
                }
            }
            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
        }
        ForEach(p.warnings, id: \.self) { w in
            Text(w).font(.system(size: 12)).foregroundStyle(c.askText).fixedSize(horizontal: false, vertical: true)
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(c.line).frame(height: 1)
                ForEach(all) { hit in
                    hitRow(hit, p, on: !ask.skipped.contains(hit.id), c)
                    Rectangle().fill(c.line).frame(height: 1)
                }
            }
        }
        .frame(maxHeight: 380)
        .fixedSize(horizontal: false, vertical: all.count <= 6)
        .opacity(ask.stale ? 0.45 : 1)
    }

    static func countLine(_ p: MeetingReplacePreview, chosen: Int) -> String {
        let n = p.hits.count
        if chosen == n { return "這一場有 \(n) 處，勾掉的不改。" }
        return "這一場有 \(n) 處，會改 \(chosen) 處，\(n - chosen) 處不改。"
    }

    private func hitRow(_ hit: MeetingReplaceHit, _ p: MeetingReplacePreview, on: Bool, _ c: MeetingColors) -> some View {
        // 清單上的新字一律是預覽那一次的字：改了「改成」還沒重新找好時，不拿新字配舊清單
        let newText = p.to
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Toggle("", isOn: Binding(get: { on }, set: { value in
                guard preview == nil else { return }
                if value { library.replaceAsk?.skipped.remove(hit.id) } else { library.replaceAsk?.skipped.insert(hit.id) }
            }))
            .toggleStyle(.checkbox).labelsHidden()
            .accessibilityLabel("\(on ? "會改" : "不改")：\(hit.before)\(hit.match)\(hit.after)")
            Group {
                if hit.place == "transcript", let start = hit.start {
                    Button { MeetingRecordPage.afterMenuCloses { player?.seek(to: start) } } label: {
                        HStack(spacing: 2) {
                            Image(systemName: "play.fill").font(.system(size: 7))
                            Text(MeetingFormat.clock(start)).font(.system(size: 11).monospacedDigit())
                        }.foregroundStyle(c.green)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("聽這一處，從 \(MeetingFormat.clock(start)) 開始")
                } else {
                    Text(hit.placeLabel).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 52, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if let who = library.detail?.display(hit.speaker), hit.place == "transcript" {
                    Text(who).font(.system(size: 11)).foregroundStyle(.secondary)
                } else if let topic = hit.topic {
                    Text(topic).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(Self.snippet(hit, to: newText, on: on, c)).font(.system(size: 13)).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                if let inside = hit.inside {
                    Text("這裡本來是「\(inside)」的一部分，先不勾").font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 7)
        .opacity(on ? 1 : 0.55)
    }

    /// 「…前文 貨客獲客 後文…」：要改的時候舊字劃掉、新字加底色；不改的照原樣。
    static func snippet(_ hit: MeetingReplaceHit, to newText: String, on: Bool, _ c: MeetingColors) -> AttributedString {
        var out = AttributedString((hit.before.count >= 12 ? "…" : "") + hit.before)
        var old = AttributedString(hit.match)
        if on {
            // 劃線用 SwiftUI 的 LineStyle 指定顏色（只寫 .single 在離屏與部分字型下畫不出來）
            old.swiftUI.strikethroughStyle = Text.LineStyle(pattern: .solid, color: c.text.opacity(0.55))
            old.foregroundColor = c.text.opacity(0.5)
            out += old
            // 劃線在部分情況畫不出來（離屏出圖實測看不到）：中間再放一個箭頭，舊字與新字一眼分得開
            var arrow = AttributedString("→")
            arrow.foregroundColor = c.text.opacity(0.4)
            out += arrow
            var new = AttributedString(newText)
            new.backgroundColor = c.greenSoft
            new.foregroundColor = c.green
            out += new
        } else {
            old.underlineStyle = .single
            out += old
        }
        out += AttributedString(hit.after + (hit.after.count >= 12 ? "…" : ""))
        return out
    }

    @ViewBuilder private func footer(_ ask: MeetingReplaceAsk, _ c: MeetingColors) -> some View {
        if ask.phase == .card, let p = ask.preview {
            if p.learned {
                Text("以後的會議本來就會這樣寫。").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("以後的會議都這樣寫", isOn: Binding(get: { ask.learn }, set: { v in if preview == nil { library.replaceAsk?.learn = v } }))
                        .toggleStyle(.checkbox).font(.system(size: 13))
                    Text("只影響會議，不影響口述。學起來的在「會議」頁的「用詞」看得到，可以停用。")
                        .font(.system(size: 11)).foregroundStyle(.secondary).padding(.leading, 20)
                }
            }
        }
        HStack(alignment: .center, spacing: 10) {
            // 卡片開著時出的錯寫在這裡（上層的提示框在卡片開著時看不到）；佔左邊那一塊，不推動右邊的按鈕
            Text(ask.error ?? "").font(.system(size: 12, weight: .medium)).foregroundStyle(c.askText)
                .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityHidden(ask.error == nil)
            Button(ask.total > 1 ? "先停" : "取消", action: close)
            if ask.total > 1 || ask.origin == .suggestions {
                Button(ask.origin == .suggestions ? "這個不用改" : "跳過這一組") {
                    guard preview == nil else { return }
                    MeetingRecordPage.afterMenuCloses {
                        guard library.replaceAsk?.phase != .loading else { return }
                        await library.skipCurrent()
                    }
                }
            }
            // 主按鈕：跟「開始錄會議」同一個強調色的實心按鈕；找的時候、清單還沒照新的字找好時只淡掉，按了不改
            Button(action: primary) {
                Text(ask.primaryTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 7).fill(accent))
                    .contentShape(RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .opacity(ask.phase == .loading || ask.stale ? 0.55 : 1)
            .accessibilityLabel(ask.primaryTitle)
        }
    }

    /// 主按鈕與輸入框的 Enter：同一件事。延到這次按鍵或點擊處理完才做。
    private func primary() {
        guard preview == nil else { return }
        MeetingRecordPage.afterMenuCloses { await library.replacePrimary() }
    }

    /// 先停／取消／Esc：延到這次按鍵或點擊處理完才關卡片。
    private func close() {
        guard preview == nil else { return }
        MeetingRecordPage.afterMenuCloses { library.closeReplace() }
    }
}

// MARK: - 會議用詞與自動換字

/// 「會議」頁的「用詞」：開會常講的詞（整理時參考）、自動換字（整理完自動換好）。只影響會議，不影響口述。
struct MeetingTermsPage: View {
    @ObservedObject var library: MeetingLibrary
    @Environment(\.colorScheme) private var scheme
    @State private var newTerm = ""
    @State private var newFrom = ""
    @State private var newTo = ""

    var body: some View {
        let c = MeetingColors(scheme)
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                Text("寫下開會常講、容易被聽錯的詞：公司名、產品名、課程用語。每一場會議整理時都會參考，也會自動換掉學過的錯字。只影響會議，不影響口述。")
                    .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                // 用詞檔有讀不懂的地方：放在最前面（不然加了詞、以為有用，其實那一行被跳過）
                if let problems = library.terms?.problems, !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(problems, id: \.self) { Text($0).font(.system(size: 12)).foregroundStyle(c.askText).fixedSize(horizontal: false, vertical: true) }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(c.askBackground))
                }
                termsSection(c)
                replacementsSection(c)
                if let not = library.terms?.not, !not.isEmpty {
                    notSection(not, c)
                }
            }
            .frame(maxWidth: 680, alignment: .leading)
            .padding(.horizontal, 34).padding(.bottom, 30)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { Task { await library.loadTerms() } }
    }

    private func section(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func termsSection(_ c: MeetingColors) -> some View {
        let terms = library.terms?.terms ?? []
        return VStack(alignment: .leading, spacing: 12) {
            section("常講的詞", "整理時會照這些寫法。開會前想到就加，例如「獲客飛輪」「迎客」。")
            if terms.isEmpty {
                Text(library.terms == nil ? "正在讀…" : "還沒有。").font(.system(size: 13)).foregroundStyle(.secondary)
            } else {
                WrapRow(spacing: 8, lineSpacing: 8) {
                    ForEach(terms, id: \.self) { term in
                        HStack(spacing: 6) {
                            Text(term).font(.system(size: 13))
                            Button {
                                MeetingRecordPage.afterMenuCloses { await library.removeTerm(term) }
                            } label: {
                                Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                                    .frame(width: 14, height: 14).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("拿掉「\(term)」")
                        }
                        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, 4)
                        .background(Capsule().fill(c.track))
                        .overlay(Capsule().strokeBorder(c.line, lineWidth: 1))
                    }
                }
            }
            HStack(spacing: 8) {
                CommitField(text: $newTerm, placeholder: "加一個詞，按 Enter", onCommit: addTerm).frame(maxWidth: 260)
                Button("加", action: addTerm).controlSize(.small)
            }
        }
    }

    private func replacementsSection(_ c: MeetingColors) -> some View {
        let rows = library.terms?.replacements ?? []
        return VStack(alignment: .leading, spacing: 12) {
            section("自動換字", "每一場整理好之前，左邊的字會換成右邊的。在記錄上改字時勾「以後的會議都這樣寫」，就會加到這裡。")
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(c.line).frame(height: 1)
                if rows.isEmpty {
                    Text(library.terms == nil ? "正在讀…" : "還沒有。在會議記錄上改字時勾「以後的會議都這樣寫」，就會出現在這裡。")
                        .font(.system(size: 13)).foregroundStyle(.secondary).padding(.vertical, 12)
                        .fixedSize(horizontal: false, vertical: true)
                    Rectangle().fill(c.line).frame(height: 1)
                }
                ForEach(rows) { r in
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            Text(r.from).foregroundStyle(c.text.opacity(0.62))
                            Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                            Text(r.to).fontWeight(.medium)
                        }
                        .font(.system(size: 14)).lineLimit(1).truncationMode(.middle)
                        .opacity(r.on ? 1 : 0.5)
                        Spacer(minLength: 12)
                        Text(r.on ? "會換" : "停用中").font(.system(size: 12)).foregroundStyle(.secondary).fixedSize()
                        Toggle("", isOn: Binding(get: { r.on }, set: { v in Task { await library.toggleReplacement(r, on: v) } }))
                            .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                            .accessibilityLabel("「\(r.from)」換成「\(r.to)」：\(r.on ? "會換" : "停用中")")
                        Button("拿掉") { MeetingRecordPage.afterMenuCloses { await library.removeReplacement(r) } }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                            .accessibilityLabel("拿掉「\(r.from) → \(r.to)」")
                    }
                    .padding(.vertical, 10)
                    Rectangle().fill(c.line).frame(height: 1)
                }
            }
            HStack(spacing: 8) {
                CommitField(text: $newFrom, placeholder: "常被寫錯的", onCommit: addReplacement).frame(width: 150)
                Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                CommitField(text: $newTo, placeholder: "要換成", onCommit: addReplacement).frame(width: 150)
                Button("加", action: addReplacement).controlSize(.small)
            }
        }
    }

    /// 第三段：按過「以後都不要提」的那幾組；拿掉之後又會提。
    private func notSection(_ rows: [MeetingTermsList.NotPair], _ c: MeetingColors) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            section("不再提的", "在記錄上按過「以後都不要提」的。拿掉之後，之後的會議又會提出來讓你看。")
            VStack(alignment: .leading, spacing: 0) {
                Rectangle().fill(c.line).frame(height: 1)
                ForEach(rows) { r in
                    HStack(spacing: 12) {
                        HStack(spacing: 8) {
                            Text(r.from).foregroundStyle(c.text.opacity(0.62))
                            Image(systemName: "arrow.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                            Text(r.to).fontWeight(.medium)
                        }
                        .font(.system(size: 14)).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 12)
                        Button("拿掉") { MeetingRecordPage.afterMenuCloses { await library.notRemove(r.from, r.to) } }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                            .accessibilityLabel("拿掉「\(r.from) → \(r.to)」，之後又會提")
                    }
                    .padding(.vertical, 10)
                    Rectangle().fill(c.line).frame(height: 1)
                }
            }
        }
    }

    private func addTerm() {
        let text = newTerm
        MeetingRecordPage.afterMenuCloses { if await library.addTerm(text) { newTerm = "" } }
    }

    private func addReplacement() {
        let (a, b) = (newFrom, newTo)
        MeetingRecordPage.afterMenuCloses {
            if await library.addReplacement(from: a, to: b) { newFrom = ""; newTo = "" }
        }
    }
}

/// 滑鼠在不在這一列（每一列自己記，滑過時不讓整份逐字稿重畫）。
struct HoverRow<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false
    var body: some View {
        content(hovered).onHover { hovered = $0 }
    }
}
