import AppKit
import SwiftUI

// 側欄「會議」：清單（上方可切到人物）、一場的記錄頁。畫面只跟 MeetingLibrary 講話，不直接改場次檔。
// 視覺跟其他頁一致：白底、細線、深綠強調（主視窗鎖淺色）。說話者每位一個低彩度顏色（SpeakerPalette）。

struct MeetingColors {
    let dark: Bool
    init(_ scheme: ColorScheme) { dark = scheme == .dark }
    var page: Color { dark ? Color(white: 0.11) : .white }
    var text: Color { dark ? Color(white: 0.92) : ink }
    var green: Color { dark ? Color(red: 0.42, green: 0.80, blue: 0.64) : accent }
    var greenSoft: Color { dark ? Color(red: 0.30, green: 0.68, blue: 0.53).opacity(0.20) : accent.opacity(0.09) }
    var line: Color { dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08) }
    var track: Color { dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05) }
    /// 比 secondary 再淡一階、但還讀得到（「還沒記住」這類狀態）。
    var faint: Color { dark ? Color.white.opacity(0.45) : Color.black.opacity(0.42) }
    var askBackground: Color { dark ? Color(red: 0.23, green: 0.20, blue: 0.12) : Color(red: 0.995, green: 0.972, blue: 0.918) }
    var askText: Color { dark ? Color(red: 0.98, green: 0.86, blue: 0.62) : Color(red: 0.45, green: 0.29, blue: 0.04) }
}

/// 側欄「會議」整段：依 library.route 換頁；指令失敗的那句話用提示框講，確認用底部一下子就收的小條。
struct MeetingSectionView: View {
    @ObservedObject var library: MeetingLibrary
    @ObservedObject var meeting: MeetingController
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let c = MeetingColors(scheme)
        ZStack(alignment: .bottom) {
            Group {
                switch library.route {
                case .list, .people, .terms: MeetingListPage(library: library, meeting: meeting)
                case .record: MeetingRecordPage(library: library)
                }
            }
            .transition(.opacity)
            MeetingNoticeBar(library: library)
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.9), value: library.route)
        .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.85), value: library.notice)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(c.page)
        .foregroundStyle(c.text)
        .tint(c.green)
        .alert("這一步沒有做成", isPresented: Binding(get: { library.message != nil }, set: { if !$0 { library.message = nil } })) {
            Button("知道了", role: .cancel) { library.message = nil }
        } message: { Text(library.message ?? "") }
        .alert(library.reprocessAsk.map(Self.reprocessTitle) ?? "",
               isPresented: Binding(get: { library.reprocessAsk != nil }, set: { if !$0 { library.reprocessAsk = nil } })) {
            Button(Self.reprocessConfirm(library.reprocessAsk)) {
                if let ask = library.reprocessAsk {
                    if let kind = ask.kind { library.resummarize(ask.summary, kind: kind, notesOnly: ask.notesOnly != nil) }
                    else { library.reprocessSession(ask.summary) }
                }
                library.reprocessAsk = nil
            }
            Button("取消", role: .cancel) { library.reprocessAsk = nil }
        } message: { Text(library.reprocessAsk.map(Self.reprocessMessage) ?? "") }
        // 輪詢的開關不只靠這裡：library.shouldPoll 每一輪都再問主視窗開著沒、是不是在這一頁。
        .onAppear { library.startPolling() }
        .onDisappear { library.stopPolling() }
        .onChange(of: meeting.processingFolder) { _, _ in Task { await library.refresh() } }
        .onChange(of: meeting.latestFolder) { _, _ in Task { await library.refresh() } }
    }

    static func reprocessTitle(_ ask: MeetingLibrary.ReprocessAsk) -> String {
        guard let kind = ask.kind else { return "重新整理「\(ask.summary.displayTitle)」？" }
        return "把「\(ask.summary.displayTitle)」改成\(kind.title)？"
    }

    static func reprocessConfirm(_ ask: MeetingLibrary.ReprocessAsk?) -> String {
        guard let ask, let kind = ask.kind else { return "重新整理" }
        return ask.notesOnly != nil ? "改成\(kind.title)" : "改了，重新整理"
    }

    /// 重新整理前的確認：照引擎查到的，講這次會丟掉哪些修改；沒有要丟的就照常講。
    /// 改種類來的先講改了會怎樣（一個人講不列要做的事），再講重新整理；只要重寫重點的講要多久、不會動到什麼。
    static func reprocessMessage(_ ask: MeetingLibrary.ReprocessAsk) -> String {
        if let kind = ask.kind, let estimate = ask.notesOnly {
            return "\(kind.explain)\n\n只會用現在的逐字稿重寫重點，\(estimate)，不會重新轉一次錄音；你改過的字和名字都留著，也可以復原。"
        }
        let why = ask.kind.map { "\($0.explain)要重新整理一次才會照新的方式整理。\n\n" } ?? ""
        let base = "會從錄音重新辨識與整理，要花幾分鐘；整理完之前不能在這場改東西。"
        guard !ask.willLose.isEmpty else { return why + base + "你在這場做過的修改會留著。" }
        let list = ask.willLose.prefix(8).map { "・\($0)" }.joined(separator: "\n")
        let more = ask.willLose.count > 8 ? "\n・還有 \(ask.willLose.count - 8) 項" : ""
        return why + "這次會丟掉這些修改：\n\(list)\(more)\n\n" + base
    }
}

/// 底部一下子就收起來的確認；帶「復原」的（例如人物頁記住聲音）多一顆按鈕。
struct MeetingNoticeBar: View {
    @ObservedObject var library: MeetingLibrary
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = MeetingColors(scheme)
        if let notice = library.notice {
            HStack(spacing: 14) {
                Text(notice).font(.system(size: 13, weight: .medium))
                if library.noticeUndo != nil || library.noticeAction != nil {
                    Button("復原") { Task { await library.undoNotice() } }
                        .buttonStyle(.plain).font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(c.dark ? c.green.opacity(0.9) : Color(red: 0.62, green: 0.88, blue: 0.75))
                        .disabled(library.working)
                }
            }
            .foregroundStyle(c.dark ? Color.black : .white)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .background(Capsule().fill(c.dark ? Color(white: 0.9) : ink.opacity(0.92)))
            .padding(.bottom, 18)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .accessibilityElement(children: .contain)
        }
    }
}

// MARK: - 清單與人物

struct MeetingListPage: View {
    @ObservedObject var library: MeetingLibrary
    /// 會議錄音（最上面那顆「開始錄會議」）；出圖或測試沒給就不畫那一列。
    var meeting: MeetingController? = nil
    @Environment(\.colorScheme) private var scheme
    @State private var trashTarget: MeetingSummary?

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 9) {
                    Text("會議記錄").font(.system(size: 11, weight: .semibold)).tracking(2).foregroundStyle(c.green)
                    Text(Self.headline(library.route)).font(.system(size: 28, weight: .semibold)).tracking(-0.5)
                }
                Spacer()
                Picker("", selection: Binding(get: { library.route == .people ? 1 : library.route == .terms ? 2 : 0 },
                                              set: { $0 == 1 ? library.showPeople() : $0 == 2 ? library.showTerms() : library.showList() })) {
                    Text("會議").tag(0)
                    Text("人物").tag(1)
                    Text("用詞").tag(2)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 210)
            }
            .padding(.horizontal, 34).padding(.top, 34).padding(.bottom, 20)
            if library.route != .people, let meeting {
                MeetingStartBar(meeting: meeting, hint: library.shortcutHint())
                    .padding(.horizontal, 34).padding(.bottom, 18)
            }
            if library.route == .people {
                MeetingPeoplePage(library: library)
            } else if library.route == .terms {
                MeetingTermsPage(library: library)
            } else if !library.loaded {
                Spacer()
                HStack { Spacer(); ProgressView().controlSize(.small); Text("正在讀會議記錄…").font(.system(size: 13)).foregroundStyle(.secondary); Spacer() }
                Spacer()
            } else if library.sessions.isEmpty {
                MeetingEmptyState(hint: library.shortcutHint(), hasButton: meeting != nil)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Rectangle().fill(c.line).frame(height: 1)
                        ForEach(library.sessions) { s in
                            row(s, c)
                            Rectangle().fill(c.line).frame(height: 1)
                        }
                    }.padding(.horizontal, 34).padding(.bottom, 30)
                }
            }
        }
        .alert(trashTarget.map { "把「\($0.displayTitle)」丟到垃圾桶？" } ?? "", isPresented: Binding(get: { trashTarget != nil }, set: { if !$0 { trashTarget = nil } })) {
            Button("丟到垃圾桶", role: .destructive) { if let s = trashTarget { Task { await library.trashSession(s) } }; trashTarget = nil }
            Button("取消", role: .cancel) { trashTarget = nil }
        } message: {
            Text("錄音、逐字稿和記錄會一起移到垃圾桶。在清空垃圾桶之前，都還可以從垃圾桶拿回來。")
        }
    }

    static func headline(_ route: MeetingLibrary.Route) -> String {
        switch route {
        case .people: return "開會遇過的人。"
        case .terms: return "開會常講的詞。"
        default: return "開會只管開會。"
        }
    }

    private func row(_ s: MeetingSummary, _ c: MeetingColors) -> some View {
        let names = s.people.map(\.display)
        let length = s.seconds != nil ? MeetingFormat.length(s.seconds) : (s.length ?? "")
        let meta = [MeetingFormat.day(s.started), length, names.isEmpty ? nil : names.joined(separator: "、")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "・")
        let suggestion = library.titleSuggestion(for: s)
        return HStack(spacing: 12) {
            Button { library.open(s.folder) } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        // 還沒命名：機器擬的名字用次要文字色（只是擬的，沒有寫進去）；已命名的不變
                        Text(suggestion ?? s.displayTitle).font(.system(size: 15, weight: .medium)).lineLimit(1)
                            .foregroundStyle(suggestion == nil ? c.text : Color.secondary)
                        Text(meta).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    if let badge = s.badge {
                        HStack(spacing: 6) {
                            if (s.status == .processing && !s.queued) || s.status == .recording {
                                Circle().fill(s.status == .recording ? Color.red : c.green).frame(width: 6, height: 6)
                            }
                            Text(badge.text).font(.system(size: 12, weight: badge.attention ? .medium : .regular))
                        }
                        .foregroundStyle(badge.attention ? c.askText : Color.secondary)
                        .padding(.horizontal, 9).padding(.vertical, 4)
                        .background(Capsule().fill(badge.attention ? c.askBackground : c.track))
                    }
                }
                .padding(.vertical, 13)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel([suggestion.map { "還沒命名，建議叫「\($0)」" } ?? s.displayTitle, meta, s.badge?.text].compactMap { $0 }.joined(separator: "，"))
            Menu { rowMenu(s) } label: { Image(systemName: "ellipsis").font(.system(size: 13)).frame(width: 24, height: 24) }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("這場的其他動作")
        }
        .contextMenu { rowMenu(s) }
    }

    @ViewBuilder private func rowMenu(_ s: MeetingSummary) -> some View {
        let busy = s.status == .recording || s.status == .processing
        Button("在 Finder 顯示") { library.revealSession(s) }
        Button("重新整理一次") { Task { await library.askReprocess(s) } }.disabled(busy || s.status == .unreadable)
        Divider()
        Button("丟到垃圾桶…", role: .destructive) { trashTarget = s }.disabled(busy)
    }
}

/// 空的清單：講清楚怎麼開始（上面那顆按鈕、快捷鍵、選單列），快捷鍵是連按兩下右 ⌘ 時畫兩個鍵帽。
struct MeetingEmptyState: View {
    let hint: String
    var hasButton = false
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let c = MeetingColors(scheme)
        VStack(spacing: 16) {
            Spacer()
            Text("還沒有會議記錄").font(.system(size: 18, weight: .medium))
            if hint.contains("右 ⌘") {
                HStack(spacing: 6) { keycap("右 ⌘", c); keycap("右 ⌘", c) }.accessibilityHidden(true)
            }
            Text(Self.line(hint, hasButton: hasButton)).font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            Spacer(); Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 34)
    }

    static func line(_ hint: String, hasButton: Bool = false) -> String {
        var ways: [String] = []
        if hasButton { ways.append("按上面的「開始錄會議」") }
        if !hint.isEmpty { ways.append(hint) }
        ways.append("從選單列按「開始錄會議」")
        let start = ways.count == 1 ? ways[0] : ways.dropLast().joined(separator: "、") + "，或" + ways[ways.count - 1]
        let end: String
        if hasButton { end = hint.isEmpty ? "結束時按同一顆按鈕。" : "結束時按同一顆按鈕，或再\(hint)。" }
        else { end = hint.hasPrefix("連按兩下") ? "結束時再\(hint)。" : "結束時再按一次。" }
        return "開會時\(start)，就開始記錄。\n\(end)"
    }

    private func keycap(_ text: String, _ c: MeetingColors) -> some View {
        Text(text).font(.system(size: 13, weight: .medium)).padding(.horizontal, 12).padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 7).fill(c.track))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(c.line, lineWidth: 1))
    }
}

struct MeetingPeoplePage: View {
    @ObservedObject var library: MeetingLibrary
    @Environment(\.colorScheme) private var scheme
    @State private var renameTarget: MeetingPerson?
    @State private var renameText = ""
    @State private var forgetTarget: MeetingPerson?

    static let forgetMessage = "會刪掉原聲記住的他的聲音特徵，以後開會不會再自動認出他。24 小時內可以找回，之後就真的沒有了。他出現過的會議記錄不會改，上面還是有他的名字。"

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("取過名字或記住聲音的人。之後開會，原聲會自動認出他們。").font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
                if let label = library.peopleUndoLabel {
                    Button { Task { await library.undoPeople() } } label: { Label("復原：\(label)", systemImage: "arrow.uturn.backward").lineLimit(1) }
                        .keyboardShortcut("z", modifiers: .command).disabled(library.working).font(.system(size: 12))
                }
            }.padding(.horizontal, 34).padding(.bottom, 12)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Rectangle().fill(c.line).frame(height: 1)
                    ForEach(library.people) { person in
                        personRow(person, c)
                        Rectangle().fill(c.line).frame(height: 1)
                    }
                    if library.people.count <= 1 {
                        Text("還沒有認識的人。在會議記錄上幫說話者取名字，或按「記住他的聲音」，他就會出現在這裡。")
                            .font(.system(size: 13)).foregroundStyle(.secondary).padding(.vertical, 16)
                    }
                }.padding(.horizontal, 34).padding(.bottom, 30)
            }
        }
        .onAppear { Task { await library.refreshPeople() } }
        .sheet(item: $renameTarget) { person in
            NameSheet(title: "幫「\(person.name)」改名字",
                      detail: "記住的聲音、出現過的每一場記錄，名字都會一起改。",
                      text: $renameText, remember: nil, confirm: "改名字") { name, _ in
                Task { await library.renamePerson(person, to: name) }
            }
        }
        .alert(forgetTarget.map { "忘記「\($0.name)」？" } ?? "", isPresented: Binding(get: { forgetTarget != nil }, set: { if !$0 { forgetTarget = nil } })) {
            Button("忘記這個人", role: .destructive) { if let p = forgetTarget { Task { await library.forgetPerson(p) } }; forgetTarget = nil }
            Button("取消", role: .cancel) { forgetTarget = nil }
        } message: {
            Text(Self.forgetMessage)
        }
    }

    /// 聲音狀態的字色：認得用正文色、還不太認得次一階、還沒記住再淡一階（圖示都一樣）。
    static func voiceColor(_ level: Int, _ c: MeetingColors) -> Color {
        switch level { case 2: return c.text; case 1: return c.text.opacity(0.68); default: return c.faint }
    }

    /// 「記住他的聲音」用哪一場：他最近出現、而且知道他在那場是哪位說話者的那一場。
    static func rememberSource(_ p: MeetingPerson) -> MeetingPerson.Appearance? {
        guard !p.isMe, !p.remembered else { return nil }
        return p.meetings.first { !$0.speaker.isEmpty }
    }

    private func personRow(_ p: MeetingPerson, _ c: MeetingColors) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text(String(p.name.prefix(1))).font(.system(size: 14, weight: .medium))
                .frame(width: 36, height: 36)
                .background(Circle().fill(p.isMe ? c.greenSoft : c.track))
                .foregroundStyle(p.isMe ? c.green : c.text)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(p.name).font(.system(size: 15, weight: .medium))
                    if p.isMe && p.name != "我" { Text("我").font(.system(size: 11)).foregroundStyle(c.green) }
                }
                Label(p.voiceText, systemImage: "waveform")
                    .font(.system(size: 12, weight: p.voiceLevel == 2 ? .medium : .regular))
                    .foregroundStyle(Self.voiceColor(p.voiceLevel, c))
                if let last = p.meetings.first {
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 11)).foregroundStyle(.secondary)
                        Text("上次").font(.system(size: 12)).foregroundStyle(.secondary)
                        Button("\(MeetingFormat.day(last.started))　\(last.title)") { open(last.folder) }
                            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                    }
                    if p.meetings.count > 1 {
                        HStack(spacing: 6) {
                            Text("出現在 \(p.meetings.count) 場").font(.system(size: 12)).foregroundStyle(.secondary)
                            ForEach(p.meetings.prefix(4), id: \.folder) { m in
                                Button(m.title) { open(m.folder) }.buttonStyle(.plain).font(.system(size: 12))
                                    .padding(.horizontal, 8).padding(.vertical, 2)
                                    .background(Capsule().fill(c.track))
                            }
                            if p.meetings.count > 4 { Text("還有 \(p.meetings.count - 4) 場").font(.system(size: 12)).foregroundStyle(.secondary) }
                        }
                    }
                } else {
                    Text("還沒有出現在整理好的會議裡").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if !p.isMe {
                Menu {
                    Button("改名字…") { renameText = p.name; renameTarget = p }
                    if let source = Self.rememberSource(p) {
                        Button("記住他的聲音（用 \(MeetingFormat.day(source.started)) \(source.title) 那一場）") {
                            Task { await library.rememberVoice(p) }
                        }
                    }
                    if p.remembered {
                        Divider()
                        Button("忘記這個人…", role: .destructive) { forgetTarget = p }
                    }
                } label: { Image(systemName: "ellipsis").font(.system(size: 13)).frame(width: 24, height: 24) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("\(p.name) 的其他動作")
                    .disabled(library.working)
            }
        }
        .padding(.vertical, 14)
    }

    private func open(_ folder: String) {
        library.open(library.meetingsDirectory.appendingPathComponent(folder, isDirectory: true))
    }
}

/// 改名字的小視窗（記錄頁與人物頁共用）。remember 是 nil 就不顯示「記住聲音」。
struct NameSheet: View {
    let title: String
    let detail: String
    @Binding var text: String
    var remember: Bool?
    let confirm: String
    let action: (String, Bool) -> Void
    @State private var rememberOn = false
    @FocusState private var focused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.system(size: 15, weight: .semibold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            TextField("名字", text: $text).textFieldStyle(.roundedBorder).focused($focused).onSubmit(submit)
            if remember != nil {
                Toggle("記住他的聲音，之後的會議自動認出", isOn: $rememberOn).font(.system(size: 13))
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(confirm, action: submit).keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(width: 380)
        .onAppear { rememberOn = remember ?? false; focused = true }
    }

    private func submit() {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        action(clean, rememberOn)
        dismiss()
    }
}

// MARK: - 一場的記錄

struct MeetingRecordPage: View {
    @ObservedObject var library: MeetingLibrary
    /// 打開時停在這一秒（不播放）；出圖用來顯示「播到哪一句」。
    var startAt: Double? = nil
    /// 失敗頁的詳細紀錄一打開就展開（出圖用）。
    var showFailureLog = false
    /// 滑鼠停在時間帶的哪一秒（出圖用）。
    var previewHover: Double? = nil
    /// 逐字稿捲到哪一句（換版面時用）；出圖可以先指定。
    var scrollMemory = TranscriptScrollMemory()
    /// 出圖用：「要改什麼？」先打好的字、正在改的那一句。
    var initialAsk = ""
    var previewEdit: (line: Int, draft: String, selection: String)? = nil
    var spotOpen = false
    /// 出圖用：一打開就攤開「原本聽到的」。
    var previewHeard = false
    /// 出圖用：新骨架的這幾個議題一打開就展開。
    var previewExpanded: Set<Int> = []
    @Environment(\.colorScheme) private var scheme
    @State private var player: MeetingPlayer?
    @State private var editingTitle = false
    @State private var titleDraft = ""
    /// 輸入框一打開就預先填好的建議名字：沒動它、只是點到別處，不算接受（只有 Enter 或按「用這個名字」才寫進去）。
    @State private var titlePrefill: String?
    /// 這一場剛按過「用這個名字」：同一顆按鈕留著、字改成「已命名」。
    @State private var acceptedFolder: URL?
    @FocusState private var titleFocused: Bool
    @State private var renameTarget: MeetingSpeaker?
    @State private var renameText = ""
    @State private var renameRemember = false

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 0) {
            header(c).padding(.horizontal, 30).padding(.top, 22).padding(.bottom, 14)
            if let detail = library.detail, let player {
                MeetingRecordBody(library: library, detail: detail, player: player, renameTarget: $renameTarget,
                                  renameText: $renameText, renameRemember: $renameRemember,
                                  scrollMemory: scrollMemory, previewHover: previewHover, initialAsk: initialAsk, previewEdit: previewEdit,
                                  spotOpen: spotOpen, previewHeard: previewHeard, previewExpanded: previewExpanded)
            } else if let progress = library.progress {
                MeetingProgressView(progress: progress, recording: library.openSummary?.status == .recording,
                                    meetingSeconds: library.openSummary?.seconds, ratio: library.processingRatio)
                    .padding(.horizontal, 30)
                Spacer()
            } else if let failure = library.failure {
                ScrollView {
                    MeetingFailureView(failure: failure, summary: library.openSummary, library: library, showLog: showFailureLog)
                        .padding(.horizontal, 30).padding(.bottom, 24)
                }
            } else {
                Spacer()
                HStack { Spacer(); ProgressView().controlSize(.small); Text("正在打開記錄…").font(.system(size: 13)).foregroundStyle(.secondary); Spacer() }
                Spacer()
            }
        }
        .onAppear { makePlayer() }
        .onChange(of: library.detail?.folder) { _, _ in makePlayer() }
        .onDisappear { player?.stop() }
        // 確認卡（全部取代、可能聽錯的詞、「要改什麼？」）：同一張卡從頭用到尾
        .sheet(item: $library.replaceAsk) { _ in ReplaceSheet(library: library, player: player) }
        .sheet(item: $renameTarget) { sp in
            NameSheet(title: sp.name == nil ? "幫「\(sp.display)」取名字" : "幫「\(sp.display)」改名字",
                      detail: "這一場記錄上的名字、重點與待辦前的稱呼會一起改。",
                      text: $renameText, remember: sp.offerRemember ? renameRemember : nil,
                      confirm: sp.name == nil ? "取名字" : "改名字") { name, remember in
                Task { await library.rename(speaker: sp.id, from: sp.display, to: name, remember: remember) }
            }
        }
    }

    private func makePlayer() {
        guard let detail = library.detail else { return }
        player?.stop()
        let next = MeetingPlayer(tracks: detail.audioTracks, duration: detail.seconds,
                                 starts: detail.lines.map(\.start), ends: detail.lines.map(\.end))
        if let startAt { next.seek(to: startAt, play: false) }
        player = next
    }

    @ViewBuilder private func header(_ c: MeetingColors) -> some View {
        let summary = library.openSummary
        let title = library.detail?.displayTitle ?? summary?.displayTitle ?? ""
        let started = library.detail?.started ?? summary?.started
        let seconds = library.detail?.seconds ?? summary?.seconds
        // 還沒命名、整理好了：標題位置顯示擬的名字（次要色），旁邊一顆「用這個名字」
        let suggestion: String? = library.detail?.titleSource == "default" ? summary.flatMap { library.titleSuggestion(for: $0) } : nil
        let accepted = library.detail.map { acceptedFolder == $0.folder } ?? false
        VStack(alignment: .leading, spacing: 6) {
            Button { player?.stop(); library.showList() } label: {
                HStack(spacing: 3) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)); Text("所有會議") }
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }.buttonStyle(.plain).keyboardShortcut("[", modifiers: .command)
            HStack(alignment: .center, spacing: 10) {
                if editingTitle {
                    TextField("標題", text: $titleDraft).textFieldStyle(.plain).font(.system(size: 22, weight: .semibold))
                        .focused($titleFocused).onSubmit { commitTitle(viaEnter: true) }.onExitCommand { editingTitle = false; titlePrefill = nil }
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(c.green.opacity(0.6), lineWidth: 1))
                        .onChange(of: titleFocused) { _, focused in if !focused && editingTitle { commitTitle(viaEnter: false) } }
                } else {
                    Text(suggestion ?? title).font(.system(size: 22, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                        .foregroundStyle(suggestion == nil ? c.text : Color.secondary)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            guard let detail = library.detail, detail.allows("set_title") else { return }
                            // 還沒命名而且有擬的名字：預先填好並全選（Enter 就接受，直接打字就取代）
                            titlePrefill = suggestion
                            titleDraft = suggestion ?? (detail.titleSource == "default" ? "" : detail.title)
                            editingTitle = true; titleFocused = true
                            if suggestion != nil {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                            }
                        }
                        .accessibilityAddTraits(library.detail != nil ? .isButton : [])
                        .accessibilityLabel(suggestion.map { "還沒命名，建議叫「\($0)」" } ?? title)
                        .accessibilityHint(library.detail != nil ? "點一下改標題" : "")
                }
                if suggestion != nil || accepted {
                    // 同一顆按鈕：按了只換字（「已命名」），不拿掉、不換成別的元件、不停用
                    Button(accepted ? "已命名" : "用這個名字") {
                        let text = suggestion
                        MeetingRecordPage.afterMenuCloses { await acceptSuggestedTitle(text) }
                    }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(c.green)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(c.greenSoft))
                    .accessibilityLabel(accepted ? "已經用建議的名字命名" : "用建議的名字「\(suggestion ?? "")」命名這一場")
                }
                Spacer(minLength: 12)
                // 轉圈圈是固定占位、只換透明度：不在別人剛點完的時候插進來把旁邊的元件擠走（被點的元件不能在同一個動作裡被換掉）
                ProgressView().controlSize(.small).opacity(library.working ? 1 : 0).accessibilityHidden(!library.working)
                if let label = library.undoButtonText {
                    // 短字（「復原：貨客 → 獲客（8 處）」）一行放得下；很長的詞在資料層兩邊各自截斷
                    Button { Task { await library.undo() } } label: {
                        Label(label, systemImage: "arrow.uturn.backward").lineLimit(1).truncationMode(.middle)
                    }
                    .font(.system(size: 12)).frame(maxWidth: 320, alignment: .trailing).fixedSize(horizontal: false, vertical: true)
                    .keyboardShortcut("z", modifiers: .command).disabled(library.working || editingTitle)
                }
                if library.detail != nil {
                    Menu {
                        Button("複製逐字稿") { library.copyText(.transcript) }
                        Button("複製整份（Markdown）") { library.copyText(.minutes) }
                        Divider()
                        Button("匯出 Markdown 檔…") { library.exportMarkdown() }
                    } label: { Text("複製重點") } primaryAction: { library.copyText(.highlights) }
                        .fixedSize()
                }
            }
            HStack(spacing: 8) {
                Text([MeetingFormat.day(started), MeetingFormat.length(seconds)].filter { !$0.isEmpty }.joined(separator: "・"))
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                // 種類選單只要有記錄就一直在：輪詢重畫、狀態變成整理中都不拿掉它（選單開著時元件不能被換掉）；
                // 不能改的時候，選了會照實講原因。
                if let detail = library.detail, let summary {
                    kindMenu(detail.sessionKind, summary)
                }
            }
        }
    }

    /// 標題下面那行旁邊：這一場是會議還是一個人講；改了會先問、再重新整理。說明直接寫在選項上，不用滑鼠提示。
    private func kindMenu(_ current: MeetingKind, _ summary: MeetingSummary) -> some View {
        Menu {
            Picker("這場是", selection: Binding(get: { current }, set: { kind in Self.afterMenuCloses { await library.askKindChange(summary, to: kind) } })) {
                ForEach(MeetingKind.allCases) { kind in Text("\(kind.title)：\(kind.explain)").tag(kind) }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            Text("・這場是\(current.title)").font(.system(size: 12)).foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton).menuIndicator(.visible).fixedSize()
        .accessibilityLabel("這場是\(current.title)，可以改")
    }

    /// 選單項目的動作延到選單完全關掉之後才做：只在一般模式的主迴圈跑（選單追蹤滑鼠時不跑），
    /// 免得選單還在收的那一刻，畫面就把它停用、換掉或插東西進來。
    static func afterMenuCloses(_ work: @escaping @MainActor () async -> Void) {
        RunLoop.main.perform(inModes: [.default]) { Task { @MainActor in await work() } }
    }

    /// 按「用這個名字」：先把按鈕換成「已命名」，沒寫成再換回來。
    private func acceptSuggestedTitle(_ text: String?) async {
        guard let text, let folder = library.detail?.folder, acceptedFolder != folder else { return }
        acceptedFolder = folder
        await library.setTitle(text)
        if library.detail?.folder == folder, library.detail?.titleSource != "user" { acceptedFolder = nil }
    }

    private func commitTitle(viaEnter: Bool) {
        guard editingTitle else { return }
        editingTitle = false
        let prefill = titlePrefill
        titlePrefill = nil
        // 預先填好的建議名字沒動、只是點到別處：不算接受
        if !viaEnter, let prefill, titleDraft.trimmingCharacters(in: .whitespacesAndNewlines) == prefill { return }
        // 清空（或打回預設的字）＝不要自己取的標題，回到預設；引擎會回這場現在的標題
        let clean = titleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty && library.detail?.titleSource != "user" { return }
        Task { await library.setTitle(clean) }
    }
}

/// 換版面（兩欄／單欄）時記住逐字稿捲到哪一句；不是 @Published，捲動時不讓整頁重畫。
/// 只記使用者自己捲進逐字稿的位置：沒捲過、或停在第一句，就是 nil（換版面後留在最上面，單欄時重點與待辦不會被推出畫面）。
final class TranscriptScrollMemory {
    var line: Int?
    init(line: Int? = nil) { self.line = line }

    /// 捲動位置變了：是使用者自己捲的才記；捲回第一句（或更上面）就清掉。
    func update(_ id: Int?, first: Int?, userScrolled: Bool) {
        guard userScrolled else { return }
        line = (id == nil || id == first) ? nil : id
    }

    /// 換版面後要不要捲回去：有記到、而且不是第一句。
    func restoreTarget(first: Int?) -> Int? {
        guard let line, line != first else { return nil }
        return line
    }
}

/// 記錄頁的本體：播放與時間帶、建議條、重點與待辦、逐字稿。
/// 內容區夠寬（900 以上）才左右兩欄（左欄約 38%）；不夠寬就單欄往下排（概述、重點、待辦在上，逐字稿在下）。
/// 這一層不看播放器的時間：只有游標、時間數字、逐字稿的「現在這一句」會跟著播放更新。
struct MeetingRecordBody: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    let player: MeetingPlayer
    @Binding var renameTarget: MeetingSpeaker?
    @Binding var renameText: String
    @Binding var renameRemember: Bool
    var scrollMemory: TranscriptScrollMemory
    var previewHover: Double? = nil
    /// 出圖用：「要改什麼？」先打好的字、正在改的那一句。
    var initialAsk = ""
    var previewEdit: (line: Int, draft: String, selection: String)? = nil
    var spotOpen = false
    /// 出圖用：一打開就攤開「原本聽到的」。
    var previewHeard = false
    var previewExpanded: Set<Int> = []
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 內容區至少這麼寬才分兩欄（App 預設視窗 1020、側欄之後約 820：單欄）。
    static let twoColumnWidth: CGFloat = 900

    static func notesWidth(_ total: CGFloat) -> CGFloat { max(340, (total * 0.38).rounded()) }

    var body: some View {
        let c = MeetingColors(scheme)
        let colors = SpeakerPalette.map(detail.speakers)
        VStack(alignment: .leading, spacing: 10) {
            // 最上面：這一場好像只有你在講（他多半是用快捷鍵開始錄、沒看到種類選項；這裡是改成一個人講的主要入口）
            if library.showsTalkHint(detail) {
                TalkHintBar(library: library, detail: detail).padding(.horizontal, 30).padding(.bottom, 2).transition(.opacity)
            }
            SpeakerTimelineView(detail: detail, player: player, colors: colors.byId, previewHover: previewHover).padding(.horizontal, 30)
            if let first = detail.suggestions.first {
                SuggestionBar(suggestion: first, total: detail.suggestions.count, detail: detail, library: library, player: player)
                    .id(first.id)
                    .transition(.asymmetric(insertion: .move(edge: .top).combined(with: .opacity), removal: .opacity))
                    .padding(.horizontal, 30)
            }
            if detail.processed && detail.allows("replace") {
                WordFixBar(library: library, detail: detail, initialAsk: initialAsk, spotInitiallyOpen: spotOpen).padding(.horizontal, 30)
            }
            Rectangle().fill(c.line).frame(height: 1).padding(.top, 2)
            GeometryReader { geo in
                if geo.size.width >= Self.twoColumnWidth {
                    HStack(alignment: .top, spacing: 0) {
                        ScrollView {
                            MeetingNotesColumn(library: library, detail: detail, player: player, colors: colors, initiallyExpanded: previewExpanded)
                                .padding(.horizontal, 30).padding(.vertical, 16)
                        }
                        .frame(width: Self.notesWidth(geo.size.width))
                        Rectangle().fill(c.line).frame(width: 1)
                        MeetingTranscriptView(library: library, detail: detail, player: player, cursor: player.cursor, colors: colors.byId,
                                              renameTarget: $renameTarget, renameText: $renameText, renameRemember: $renameRemember,
                                              editor: library.lineEditor, memory: scrollMemory, previewEdit: previewEdit, previewHeard: previewHeard)
                    }
                } else {
                    MeetingTranscriptView(library: library, detail: detail, player: player, cursor: player.cursor, colors: colors.byId,
                                          renameTarget: $renameTarget, renameText: $renameText, renameRemember: $renameRemember,
                                          editor: library.lineEditor, memory: scrollMemory, previewEdit: previewEdit, previewHeard: previewHeard,
                                          notes: AnyView(MeetingNotesColumn(library: library, detail: detail, player: player, colors: colors, initiallyExpanded: previewExpanded)
                                            .padding(.horizontal, 6).padding(.bottom, 22)))
                }
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.88), value: detail.suggestions.first?.id)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: library.showsTalkHint(detail))
    }
}

/// 概述、重點、待辦（舊版場次：一句話加「重新整理一次」）。
struct MeetingNotesColumn: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    let player: MeetingPlayer
    let colors: (byId: [String: SpeakerColor], byName: [String: SpeakerColor])
    /// 出圖用：新骨架一打開就展開這幾個議題。
    var initiallyExpanded: Set<Int> = []
    @Environment(\.colorScheme) private var scheme
    @State private var hoveredAction: Int?

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 18) {
            if !detail.processed {
                VStack(alignment: .leading, spacing: 12) {
                    Text("這場是舊版整理的，還沒有重點與待辦。").font(.system(size: 14, weight: .medium))
                        .fixedSize(horizontal: false, vertical: true)
                    if let summary = library.openSummary {
                        Button("重新整理一次") { Task { await library.askReprocess(summary) } }
                            .buttonStyle(.borderedProminent).disabled(library.working)
                    }
                }
            } else {
                // 逐字稿改過、重點還是舊的字：重點上方一條「重新整理重點」（整理中同一條顯示進度）
                // 舊版整理、新整理法沒做成的那一句（outlineNote）在的時候，整理中的進度由那一句自己的按鈕顯示
                let edited = detail.notesStale || detail.editsSinceSummary > 0
                if edited || (library.resummarizingOpen && detail.outlineNote == nil) {
                    NotesStaleBar(library: library, detail: detail)
                }
                if !detail.broken.isEmpty, let reason = detail.reason {
                    Text(reason).font(.system(size: 13)).foregroundStyle(c.askText).fixedSize(horizontal: false, vertical: true)
                }
                if detail.showsOutline, let outline = detail.outline {
                    MeetingOutlineNotes(library: library, detail: detail, outline: outline, player: player, colors: colors,
                                        initiallyExpanded: initiallyExpanded)
                } else {
                    if let note = detail.outlineNote {
                        MeetingOutlineNoteLine(library: library, text: note, detail: detail, showsButton: !edited)
                    }
                    oldNotes(c)
                }
                // 開會時自己記的隨手記：原樣、帶時間，點時間從那裡聽
                if let yours = detail.yours {
                    VStack(alignment: .leading, spacing: 8) {
                        label(MeetingDetail.yoursTitle)
                        ForEach(yours.points) { point in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                // 換得出這場的第幾秒就給可以點的時間；換不出來只寫按下的時刻（兩個不同時出現）
                                if point.start == nil, let clock = point.clock {
                                    MeetingYoursClock(clock: clock).frame(width: 54, alignment: .leading)
                                } else {
                                    timeButton(point.start, c)
                                }
                                Text(point.text).font(.system(size: 13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    /// 現在（0.9.18 以前）的樣子：總覽、重點、要做的事。沒有新骨架的場次照這樣顯示。
    @ViewBuilder private func oldNotes(_ c: MeetingColors) -> some View {
                if !detail.overview.isEmpty {
                    Text(detail.overview).font(.system(size: 13)).lineSpacing(4).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                VStack(alignment: .leading, spacing: 8) {
                    label("重點")
                    if detail.notesFailed {
                        Text(detail.yours == nil ? "這場的重點沒有整理成功。" : "這場的重點沒有整理成功；你記的都在下面。")
                            .font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if detail.topics.allSatisfy({ $0.points.isEmpty }) {
                        Text("這場沒有整理出重點。").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    ForEach(detail.topics) { section in
                        if detail.topics.count > 1 && !section.title.isEmpty {
                            Text(section.title).font(.system(size: 12, weight: .semibold)).padding(.top, 4)
                        }
                        ForEach(section.points) { point in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                timeButton(point.start, c)
                                Text(point.text).font(.system(size: 13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
                // 整理沒做成就沒有待辦可講（不寫「這場沒有要做的事」）；一個人講的整塊不出現（連標題都不要）
                if detail.sessionKind != .talk && (!detail.notesFailed || !detail.actions.isEmpty) {
                    VStack(alignment: .leading, spacing: 10) {
                        label("要做的事")
                        if detail.actions.isEmpty {
                            Text("這場沒有要做的事。").font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        ForEach(detail.actions) { action in actionRow(action, c) }
                    }
                }
    }

    /// 待辦：勾選框＋文字自己換行；負責人（帶他的顏色）與時間放在下面一行小字。
    /// 滑過去右邊出現「這不是待辦」的小按鈕（右鍵選單也有），按了從待辦拿掉、可以復原。
    private func actionRow(_ action: MeetingAction, _ c: MeetingColors) -> some View {
        let who = detail.speaker(action.speaker)
        let canRemove = detail.allows("remove_action") && !library.working
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Toggle("", isOn: Binding(get: { action.done }, set: { value in Task { await library.checkAction(action.id, done: value) } }))
                .toggleStyle(.checkbox).labelsHidden()
                .disabled(library.working || !detail.allows("check_action"))
                .accessibilityLabel(action.text)
            VStack(alignment: .leading, spacing: 3) {
                Text(action.text).font(.system(size: 13)).lineSpacing(2).strikethrough(action.done, color: .secondary)
                    .foregroundStyle(action.done ? Color.secondary : c.text)
                    .fixedSize(horizontal: false, vertical: true)
                if who != nil || action.start != nil {
                    HStack(spacing: 10) {
                        if let who {
                            HStack(spacing: 5) {
                                Circle().fill(colors.byId[who.id]?.fill ?? .gray).frame(width: 7, height: 7)
                                Text(who.display).font(.system(size: 11, weight: .medium)).foregroundStyle(colors.byId[who.id]?.ink ?? .secondary)
                            }
                        }
                        if action.start != nil { timeButton(action.start, c, compact: true) }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { Task { await library.removeAction(action.id) } } label: {
                Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).frame(width: 20, height: 20)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("這不是待辦：\(action.text)")
            .opacity(hoveredAction == action.id && canRemove ? 1 : 0)
            .disabled(!canRemove)
        }
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hoveredAction = action.id } else if hoveredAction == action.id { hoveredAction = nil }
        }
        .contextMenu {
            Button("這不是待辦") { Task { await library.removeAction(action.id) } }.disabled(!canRemove)
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
    }

    @ViewBuilder private func timeButton(_ start: Double?, _ c: MeetingColors, compact: Bool = false) -> some View {
        if let start {
            Button { player.seek(to: start) } label: {
                HStack(spacing: 2) {
                    Image(systemName: "play.fill").font(.system(size: compact ? 7 : 8))
                    Text(MeetingFormat.clock(start)).font(.system(size: compact ? 11 : 12).monospacedDigit())
                }.foregroundStyle(c.green).frame(width: compact ? nil : 54, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(!player.hasAudio)
            .accessibilityLabel("從 \(MeetingFormat.clock(start)) 開始聽")
        } else if !compact {
            Color.clear.frame(width: 54, height: 1)
        }
    }
}

/// 播放鍵＋「誰在什麼時候講話」的細時間帶＋圖例。點或拖曳帶子就跳過去；滑過時出一條細線與「時間・誰」。
/// 帶子本身不跟著播放重畫；只有播放鍵、游標、時間數字各自看播放器。
struct SpeakerTimelineView: View {
    let detail: MeetingDetail
    let player: MeetingPlayer
    let colors: [String: SpeakerColor]
    /// 出圖用：假裝滑鼠停在這一秒。
    var previewHover: Double? = nil
    @Environment(\.colorScheme) private var scheme
    @State private var hoverX: CGFloat?

    static let bandHeight: CGFloat = 10
    static let rowHeight: CGFloat = 24

    /// 滑過的那一秒是誰在講（沒人講就只有時間）。
    static func hoverLabel(at t: Double, bands: [RecordTimeline.Band], detail: MeetingDetail) -> String {
        let who = bands.first { $0.start <= t && t <= $0.end }.flatMap { detail.display($0.speaker) }
        return [MeetingFormat.clock(t), who].compactMap { $0 }.joined(separator: "・")
    }

    var body: some View {
        let c = MeetingColors(scheme)
        let bands = RecordTimeline.bands(detail.lines.map { ($0.start, $0.end, $0.speaker) })
        let duration = max(detail.seconds, detail.lines.last?.end ?? 0, 1)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 10) {
                PlayButton(player: player)
                GeometryReader { geo in
                    let hover = hoverX ?? previewHover.map { CGFloat($0 / duration) * geo.size.width }
                    ZStack(alignment: .leading) {
                        Canvas { ctx, size in
                            let y = (size.height - Self.bandHeight) / 2
                            let frame = CGRect(x: 0, y: y, width: size.width, height: Self.bandHeight)
                            ctx.fill(Path(roundedRect: frame, cornerRadius: Self.bandHeight / 2), with: .color(c.track))
                            ctx.clip(to: Path(roundedRect: frame, cornerRadius: Self.bandHeight / 2))
                            for band in RecordTimeline.screenBands(bands, duration: duration, width: Double(size.width)) {
                                let x0 = band.start / duration * size.width, x1 = band.end / duration * size.width
                                let rect = CGRect(x: x0, y: y, width: max(1, x1 - x0 - 0.5), height: Self.bandHeight)
                                ctx.fill(Path(rect), with: .color(colors[band.speaker]?.fill ?? Color.gray))
                            }
                        }
                        Playhead(player: player, duration: duration, width: geo.size.width, color: c.text, height: Self.rowHeight)
                        if let hover {
                            Rectangle().fill(c.text.opacity(0.55)).frame(width: 1, height: Self.rowHeight)
                                .offset(x: min(geo.size.width - 1, max(0, hover)))
                                .allowsHitTesting(false)
                            let t = RecordTimeline.time(x: hover, width: geo.size.width, duration: duration)
                            Text(Self.hoverLabel(at: t, bands: bands, detail: detail))
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(c.dark ? Color.black : .white)
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(Capsule().fill(c.dark ? Color(white: 0.9) : ink.opacity(0.88)))
                                .fixedSize()
                                .alignmentGuide(.leading) { d in
                                    // 標籤置中在細線上，貼邊時不超出帶子
                                    -min(max(0, hover - d.width / 2), max(0, geo.size.width - d.width))
                                }
                                .offset(y: -(Self.rowHeight / 2 + 12))
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(height: Self.rowHeight).frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p): hoverX = p.x
                        case .ended: hoverX = nil
                        }
                    }
                    .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                        player.seek(to: RecordTimeline.time(x: value.location.x, width: geo.size.width, duration: duration))
                    })
                    .accessibilityElement()
                    .accessibilityLabel("誰在什麼時候講話，點一下從那裡聽")
                    .accessibilityValue("共 \(MeetingFormat.clock(duration))")
                    .accessibilityAdjustableAction { direction in
                        player.seek(to: player.position + (direction == .increment ? 10 : -10), play: player.playing)
                    }
                }
                .frame(height: Self.rowHeight)
                .zIndex(1)
                PlaybackClock(player: player, duration: duration)
            }
            WrapRow(spacing: 16, lineSpacing: 6) {
                ForEach(detail.speakers.sorted { ($0.isMe ? 2 : $0.share) > ($1.isMe ? 2 : $1.share) }) { sp in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2.5).fill(colors[sp.id]?.fill ?? .gray).frame(width: 10, height: 10)
                        Text(sp.display).font(.system(size: 12, weight: .medium))
                        Text("\(Int((sp.share * 100).rounded()))%").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                if !player.hasAudio {
                    Text("這場的錄音檔不在了，只能看文字").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 36)
            // 整理時把幾乎沒聲音的電腦那條錄音清掉了：播放那一列下面講一句（跟上面同一種小字）
            if let note = detail.systemAudioNote {
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 36)
            }
            // 同一場重複的提示音沒有轉成文字（0.9.18）：跟電腦錄音的說明放一起
            if let note = detail.systemSoundsNote {
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.leading, 36)
            }
        }
    }
}

struct PlayButton: View {
    @ObservedObject var player: MeetingPlayer
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let c = MeetingColors(scheme)
        Button { player.toggle() } label: {
            Image(systemName: player.playing ? "pause.fill" : "play.fill").font(.system(size: 10))
                .frame(width: 26, height: 26)
                .background(Circle().fill(c.track))
                .overlay(Circle().strokeBorder(c.line, lineWidth: 1))
        }
        .buttonStyle(.plain).disabled(!player.hasAudio)
        .accessibilityLabel(player.playing ? "暫停" : "播放")
    }
}

struct Playhead: View {
    @ObservedObject var player: MeetingPlayer
    let duration: Double
    let width: CGFloat
    let color: Color
    var height: CGFloat = 24
    var body: some View {
        Rectangle().fill(color).frame(width: 2, height: height)
            .offset(x: min(width - 2, max(0, player.position / duration * width - 1)))
            .opacity(player.playing || player.position > 0 ? 1 : 0)
            .allowsHitTesting(false)
    }
}

struct PlaybackClock: View {
    @ObservedObject var player: MeetingPlayer
    let duration: Double
    var body: some View {
        Text("\(MeetingFormat.clock(player.position)) / \(MeetingFormat.clock(duration))")
            .font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary).fixedSize()
            .accessibilityLabel("播到 \(MeetingFormat.clock(player.position))，共 \(MeetingFormat.clock(duration))")
    }
}

/// 放不下就換行的一排（圖例用；說話者多、視窗窄也不會擠成一行）。
struct WrapRow: Layout {
    var spacing: CGFloat = 12
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, lineHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > width { y += lineHeight + lineSpacing; x = 0; lineHeight = 0 }
            x += size.width + spacing
            widest = max(widest, x - spacing)
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: width.isFinite ? width : widest, height: y + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, lineHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX { y += lineHeight + lineSpacing; x = bounds.minX; lineHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
    }
}

/// 建議條：一行、一次只出一條；處理完換下一條，全部處理完就消失。
/// 「說話者 3 是張雅婷嗎？」〔聽這一句〕……〔是，記住他〕〔不是〕1／2。按鈕直接講清楚按了會做什麼。
struct SuggestionBar: View {
    let suggestion: MeetingSuggestion
    let total: Int
    let detail: MeetingDetail
    @ObservedObject var library: MeetingLibrary
    let player: MeetingPlayer
    @Environment(\.colorScheme) private var scheme

    /// 名字建議的問句。
    /// `present`（在場名單來的）：只知道是在場的其中一位，問法改成「是在場的哪一位」。
    /// `marked`（錄音中點名、但當時不只一位在講）：問法跟一般一樣，理由放在「聽這一句」的提示。
    static func question(display: String, names: [String], kind: String? = nil) -> String {
        if kind == "present" { return names.count == 1 ? "\(display) 是在場的\(names[0])嗎？" : "\(display) 是在場的哪一位？" }
        return names.count == 1 ? "\(display) 是\(names[0])嗎？" : "\(display) 是\(names.joined(separator: "還是"))？"
    }

    /// 「是」的按鈕字：會記住聲音就講出來。
    static func yesLabel(canRemember: Bool) -> String { canRemember ? "是，記住他" : "是" }

    var body: some View {
        let c = MeetingColors(scheme)
        HStack(spacing: 10) {
            switch suggestion {
            case .name(let speaker, let display, _, let names, _):
                let sp = detail.speaker(speaker)
                Text(Self.question(display: display, names: names, kind: sp?.suggestion?.kind)).font(.system(size: 13, weight: .medium)).lineLimit(1)
                listen(sp?.suggestion, c)
                Spacer(minLength: 8)
                if names.count == 1 {
                    Button(Self.yesLabel(canRemember: sp?.canRemember == true)) {
                        Task { await library.acceptName(speaker: speaker, display: display, name: names[0]) }
                    }.disabled(!detail.allows("confirm"))
                } else {
                    ForEach(names, id: \.self) { name in
                        Button(name) { Task { await library.acceptName(speaker: speaker, display: display, name: name) } }
                            .disabled(!detail.allows("confirm"))
                    }
                }
                Button(names.count == 1 ? "不是" : "都不是") { Task { await library.dismiss(suggestion) } }
                    .disabled(!detail.allows("dismiss_suggestion"))
            case .fix(let fix):
                Text("「\(fix.heard)」要改成「\(fix.name)」嗎？").font(.system(size: 13, weight: .medium)).lineLimit(1)
                if let at = Self.fixListenAt(fix, detail: detail, hasAudio: player.hasAudio) {
                    listenButton(at: at, help: nil, c)
                }
                Spacer(minLength: 8)
                Button(fix.kind == "term" ? "改，以後都記得" : "改") { Task { await library.applyFix(fix) } }
                    .disabled(!detail.allows("apply_fix"))
                Button("不用") { Task { await library.dismiss(suggestion) } }.disabled(!detail.allows("dismiss_suggestion"))
            }
            if total > 1 {
                Text("1／\(total)").font(.system(size: 11).monospacedDigit()).foregroundStyle(c.askText.opacity(0.75)).fixedSize()
                    .accessibilityLabel("第 1 條，共 \(total) 條")
            }
        }
        .controlSize(.small)
        .foregroundStyle(c.askText)
        .disabled(library.working)
        .font(.system(size: 13))
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(c.askBackground))
    }

    /// 「聽這一句」：播引擎根據的那一句；為什麼這樣猜放在滑過的提示。
    /// 名字建議「聽這一句」從哪裡放；這一位那一條的錄音清掉了（引擎的 listen 是 null）就沒有這顆。
    static func nameListenAt(_ s: MeetingSpeaker.NameSuggestion?, speaker: MeetingSpeaker?, detail: MeetingDetail, hasAudio: Bool) -> Double? {
        guard hasAudio, let s, let at = s.evidence.first?.start ?? s.at else { return nil }
        guard detail.canListen(track: speaker?.track) else { return nil }
        return at
    }
    /// 寫法建議「聽這一句」從哪裡放：跟點句子一樣，那一條清掉了也照樣從那個時間播剩下的錄音。
    static func fixListenAt(_ fix: MeetingFix, detail: MeetingDetail, hasAudio: Bool) -> Double? {
        guard hasAudio, let at = fix.start else { return nil }
        return at
    }

    @ViewBuilder private func listen(_ s: MeetingSpeaker.NameSuggestion?, _ c: MeetingColors) -> some View {
        if let s, let at = Self.nameListenAt(s, speaker: detail.speakers.first { $0.suggestion == s }, detail: detail, hasAudio: player.hasAudio) {
            let help = [s.why, s.evidence.first.map { "「\($0.text)」" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
            listenButton(at: at, help: help.isEmpty ? nil : help, c)
        }
    }

    private func listenButton(at: Double, help: String?, _ c: MeetingColors) -> some View {
        Button { player.seek(to: at) } label: {
            HStack(spacing: 4) {
                Image(systemName: "play.fill").font(.system(size: 8))
                Text("聽這一句").font(.system(size: 12))
            }
            .foregroundStyle(c.askText.opacity(0.9))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("聽這一句，從 \(MeetingFormat.clock(at)) 開始")
    }
}

/// 逐字稿：每一段開頭是說話者（色點＋他的顏色＋下面一行小字時間），右邊是文字。
/// 名字欄的寬度跟著這一場最長的名字（最寬 104，再長就換行，不截斷）。
/// 幾千句也只畫看得到的那幾句；只看 cursor（句子換了才更新），播到哪一句有標示並自動捲過去（使用者自己在捲時不搶）。
/// notes 有值時（單欄）放在逐字稿上面、一起捲。換版面時從 memory 回到原本那一句。
struct MeetingTranscriptView: View {
    @ObservedObject var library: MeetingLibrary
    let detail: MeetingDetail
    let player: MeetingPlayer
    @ObservedObject var cursor: PlaybackCursor
    let colors: [String: SpeakerColor]
    @Binding var renameTarget: MeetingSpeaker?
    @Binding var renameText: String
    @Binding var renameRemember: Bool
    /// 正在改的那一句、改到一半的字、輸入框裡選中的字（在資料層：換版面時不會不見）。
    @ObservedObject var editor: MeetingLineEditor
    var memory = TranscriptScrollMemory()
    /// 出圖用：一打開就在改的那一句。
    var previewEdit: (line: Int, draft: String, selection: String)? = nil
    var previewHeard = false
    var notes: AnyView? = nil
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lastUserScroll = Date.distantPast
    @State private var monitor: Any?
    private var editingLine: Int? { editor.editing(in: detail.folder) }
    /// 「看原本聽到的」：全部打開，或只打開某幾句。
    @State private var showHeard = false
    @State private var revealed: Set<Int> = []

    static let nameFont = NSFont.systemFont(ofSize: 13, weight: .medium)
    static let maxNameWidth: CGFloat = 104

    /// 逐字稿裡的一列：一句話，或夾在句子之間的「沒轉出字」那一列（不是句子，不能改、不能點名字）。
    struct Item: Identifiable {
        let id: Int                  // 句子用 MeetingLine.id；缺字列用負數（-1 - 缺字的編號）。全部是 Int，捲動位置（Int?）才認得每一列、不會碰到別種型別的 id
        let index: Int?              // detail.lines 的位置
        let gap: MeetingGap?
        /// 這一句前面剛好是缺字列：說話者的名字要再寫一次。
        var afterGap = false
    }

    /// 缺字列照時間夾進去：放在第一句開始時間不早於它的句子前面。沒有缺字就是原本的每一句。
    static func items(lines: [MeetingLine], gaps: [MeetingGap]) -> [Item] {
        var out: [Item] = []
        out.reserveCapacity(lines.count + gaps.count)
        var g = 0
        for (i, line) in lines.enumerated() {
            var afterGap = false
            while g < gaps.count, gaps[g].start <= line.start {
                out.append(Item(id: -1 - gaps[g].id, index: nil, gap: gaps[g])); g += 1; afterGap = true
            }
            out.append(Item(id: line.id, index: i, gap: nil, afterGap: afterGap))
        }
        while g < gaps.count { out.append(Item(id: -1 - gaps[g].id, index: nil, gap: gaps[g])); g += 1 }
        return out
    }

    /// 名字欄寬：最長的名字（加色點）量出來，介於 56 與 104 之間。
    static func nameColumnWidth(_ names: [String]) -> CGFloat {
        let widest = names.map { ($0 as NSString).size(withAttributes: [.font: nameFont]).width }.max() ?? 0
        return min(maxNameWidth, max(56, ceil(widest) + 13 + 2))
    }

    var body: some View {
        let c = MeetingColors(scheme)
        let currentID = cursor.line.map { detail.lines[$0].id }
        let nameWidth = Self.nameColumnWidth(detail.speakers.map(\.display))
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let notes {
                        notes
                        Rectangle().fill(c.line).frame(height: 1).padding(.bottom, 16)
                    }
                    transcriptHeader(c).padding(.bottom, 8)
                    if detail.lines.isEmpty {
                        Text("這場沒有辨識到說話。").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    ForEach(Self.items(lines: detail.lines, gaps: detail.gaps)) { item in
                        if let gap = item.gap {
                            gapRow(gap, nameWidth: nameWidth, c).id(item.id)
                        } else if let index = item.index {
                            let line = detail.lines[index]
                            let first = index == 0 || detail.lines[index - 1].speaker != line.speaker || item.afterGap
                            row(line, first: first, current: line.id == currentID, nameWidth: nameWidth, c)
                                .id(item.id)
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 24).padding(.vertical, 16)
            }
            .scrollPosition(id: Binding(get: { memory.line }, set: { id in
                memory.update(id, first: detail.lines.first?.id, userScrolled: Date().timeIntervalSince(lastUserScroll) < 1.5)
            }), anchor: .top)
            .onAppear {
                // 換版面後回到原本那一句（使用者真的捲進逐字稿才回去；沒捲過就留在最上面）
                if let id = memory.restoreTarget(first: detail.lines.first?.id) { proxy.scrollTo(id, anchor: .top) }
            }
            .onChange(of: currentID) { _, id in
                guard let id, player.playing, Date().timeIntervalSince(lastUserScroll) > 2.5 else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .onAppear {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
                lastUserScroll = Date(); return event
            }
            if let p = previewEdit, editingLine == nil {
                editor.begin(detail.folder, line: p.line, text: p.draft); editor.selection = p.selection
            }
            if previewHeard { showHeard = true }
        }
        .onDisappear { if let monitor { NSEvent.removeMonitor(monitor) }; monitor = nil }
    }

    /// 名字選單裡哪些能用（照引擎的 can；舊版場次也能改名、合併、這一句不是他、記住聲音）。
    private var canEditNames: Bool {
        ["rename", "merge", "move", "remember"].contains { detail.allows($0) }
    }

    /// 「逐字稿」那一行：改過幾句、「看原本聽到的」。
    private func transcriptHeader(_ c: MeetingColors) -> some View {
        let changed = detail.lines.filter { $0.edited || $0.heard != nil }.count
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                Text("逐字稿").font(.system(size: 12)).foregroundStyle(.secondary)
                if changed > 0 {
                    Text("\(changed) 句跟原本聽到的不一樣").font(.system(size: 12)).foregroundStyle(c.faint)
                    Button(showHeard ? "收起原本聽到的" : "看原本聽到的") {
                        MeetingRecordPage.afterMenuCloses { showHeard.toggle(); if !showHeard { revealed = [] } }
                    }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                }
                Spacer(minLength: 0)
            }
            // 有缺字才出現：這場有幾處、共約多久沒有轉出字
            if let summary = MeetingGap.summary(detail.gaps) {
                Text(summary).font(.system(size: 12)).foregroundStyle(c.askText)
            }
        }
    }

    /// 「有聲音但沒轉出字」的那一列：不是一句話（不能改字、不能改說話人、不進複製與匯出），只有一顆「聽這一段」從那裡開始放原聲。
    private func gapRow(_ gap: MeetingGap, nameWidth: CGFloat, _ c: MeetingColors) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(MeetingFormat.clock(gap.start)).font(.system(size: 10).monospacedDigit()).foregroundStyle(c.faint)
                .frame(width: nameWidth, alignment: .leading)
            HStack(spacing: 12) {
                Text(gap.text).font(.system(size: 12)).foregroundStyle(c.askText).fixedSize(horizontal: false, vertical: true)
                Button {
                    MeetingRecordPage.afterMenuCloses { player.seek(to: gap.start) }
                } label: {
                    HStack(spacing: 4) { Image(systemName: "play.fill").font(.system(size: 8)); Text("聽這一段").font(.system(size: 12)) }
                        .foregroundStyle(c.green)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("聽這一段，從 \(MeetingFormat.clock(gap.start)) 開始")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 6).fill(c.askBackground))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
    }

    /// 能不能改字（改這句、全部取代）：照引擎的 can；整理中不改。
    private var canEditWords: Bool { detail.allows("edit_line") }

    /// 開始改一句。另一句改到一半、字有動過：先存那一句（跟改標題一樣，換地方就存）。
    private func beginEdit(_ line: MeetingLine) {
        guard canEditWords else { return }
        if let open = editingLine, open != line.id, let other = detail.lines.first(where: { $0.id == open }) {
            let text = editor.draft
            if text.trimmingCharacters(in: .whitespacesAndNewlines) != other.text { Task { await library.editLine(other, to: text) } }
        }
        editor.begin(detail.folder, line: line.id, text: line.text)
    }

    /// 存這一句：延到這次按鍵或點擊處理完才換掉輸入框；沒存成就把改到一半的字放回去。
    private func commitEdit(_ line: MeetingLine) {
        guard editingLine == line.id else { return }
        let text = editor.draft
        let folder = detail.folder
        MeetingRecordPage.afterMenuCloses {
            guard editor.editing(in: folder) == line.id else { return }
            await library.commitLineEdit(line, text: text)
        }
    }

    private func cancelEdit() {
        MeetingRecordPage.afterMenuCloses { editor.end() }
    }

    /// 選字後那顆按鈕的字：沒選到字也是同一顆（按了打開空的全部取代）。
    static func selectionButtonTitle(_ selection: String) -> String {
        selection.isEmpty || selection.count > 30 ? "先選一段字，或直接按全部取代…" : "把「\(MeetingLibrary.short(selection, limit: 10))」全部改…"
    }

    /// 這一句的字：平常點了從這一句聽；改的時候同一個位置疊上輸入框（整列不換掉，字只是先藏起來）。
    private func lineText(_ line: MeetingLine, editing: Bool, _ c: MeetingColors) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .topLeading) {
                Text(line.text).font(.system(size: 13)).lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture { player.seek(to: line.start) }
                    .accessibilityAddTraits(.isButton)
                    .accessibilityHint("從這一句開始聽")
                    .opacity(editing ? 0 : 1)
                    .allowsHitTesting(!editing)
                    .accessibilityHidden(editing)
                if editing {
                    CommitField(text: $editor.draft, size: 13, autoFocus: true, emphasized: true,
                                onCommit: { commitEdit(line) }, onCancel: cancelEdit, onSelection: { editor.selection = $0 })
                        .padding(.horizontal, -5).padding(.vertical, -2)
                }
            }
            if editing {
                HStack(spacing: 12) {
                    Text("Enter 存好・Esc 取消").font(.system(size: 11)).foregroundStyle(c.faint)
                    Button("取消") { cancelEdit() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                    // 永遠是同一顆按鈕：沒選到字時換字、按了打開空的全部取代（不在按鈕與說明字之間切換）
                    Button(Self.selectionButtonTitle(editor.selection)) {
                        let picked = editor.selection.count <= 30 ? editor.selection : ""
                        MeetingRecordPage.afterMenuCloses { library.openReplaceForm(from: picked) }
                    }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                }
            }
            if let heard = line.heard, showHeard || revealed.contains(line.id) {
                Text("原本聽到：\(heard)").font(.system(size: 12)).foregroundStyle(c.faint).lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 右邊：改過的小標記（點了看原本聽到的）、「改這句」（滑過才看得到；改的時候變成「存好」，同一顆按鈕）。
    private func lineTools(_ line: MeetingLine, editing: Bool, hovered: Bool, _ c: MeetingColors) -> some View {
        HStack(spacing: 10) {
            if line.edited || line.heard != nil {
                Button(revealed.contains(line.id) || showHeard ? "收起" : (line.edited ? "改過" : "自動換過")) {
                    MeetingRecordPage.afterMenuCloses {
                        if showHeard { showHeard = false; revealed = [] }
                        else if revealed.contains(line.id) { revealed.remove(line.id) } else { revealed.insert(line.id) }
                    }
                }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(c.faint)
                .accessibilityLabel(line.edited ? "這句改過，看原本聽到的" : "這句有自動換字，看原本聽到的")
            }
            if canEditWords {
                Button(editing ? "存好" : "改這句") {
                    if editing { commitEdit(line) } else { MeetingRecordPage.afterMenuCloses { beginEdit(line) } }
                }
                    .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(c.green)
                    .opacity(editing || hovered ? 1 : 0)
                    .allowsHitTesting(editing || hovered)
                    .accessibilityLabel(editing ? "存好這一句" : "改這一句的字")
            }
        }
        .fixedSize()
    }

    private func row(_ line: MeetingLine, first: Bool, current: Bool, nameWidth: CGFloat, _ c: MeetingColors) -> some View {
        let sp = detail.speaker(line.speaker)
        let editing = editingLine == line.id
        return HoverRow { hovered in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if first, let sp {
                    VStack(alignment: .leading, spacing: 2) {
                        if canEditNames {
                            Menu { nameMenu(sp, line) } label: { nameLabel(sp) }
                                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
                                .disabled(library.working)
                                .accessibilityLabel("\(sp.display)，點一下改名、合併或記住聲音")
                        } else {
                            nameLabel(sp)
                        }
                        Text(MeetingFormat.clock(line.start)).font(.system(size: 10).monospacedDigit()).foregroundStyle(c.faint)
                            .padding(.leading, 13)
                    }
                } else if first {
                    Text(MeetingFormat.clock(line.start)).font(.system(size: 10).monospacedDigit()).foregroundStyle(c.faint)
                } else {
                    Text(" ").font(.system(size: 13))
                }
            }
            .frame(width: nameWidth, alignment: .leading)
            lineText(line, editing: editing, c)
            lineTools(line, editing: editing, hovered: hovered, c)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .padding(.top, first ? 8 : 0)
        .background(RoundedRectangle(cornerRadius: 6).fill(current && !editing ? c.greenSoft : Color.clear))
        .overlay(alignment: .leading) {
            if current && !editing { RoundedRectangle(cornerRadius: 1).fill(c.green).frame(width: 2).padding(.vertical, 3) }
        }
        .contextMenu {
            if canEditWords {
                Button("改這句") { MeetingRecordPage.afterMenuCloses { beginEdit(line) } }
                Button("全部取代…") { MeetingRecordPage.afterMenuCloses { library.openReplaceForm() } }
                if line.heard != nil {
                    Button(revealed.contains(line.id) ? "收起原本聽到的" : "看原本聽到的") {
                        MeetingRecordPage.afterMenuCloses { if revealed.contains(line.id) { revealed.remove(line.id) } else { revealed.insert(line.id) } }
                    }
                }
                if sp != nil && canEditNames { Divider() }
            }
            if let sp, canEditNames { nameMenu(sp, line) }
        }
        }
    }

    private func nameLabel(_ sp: MeetingSpeaker) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Circle().fill(colors[sp.id]?.fill ?? .gray).frame(width: 8, height: 8)
            Text(sp.display).font(.system(size: 13, weight: .medium)).foregroundStyle(colors[sp.id]?.ink ?? .secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// 點名字出的選單：改名、其實是另一位（合併）、記住他的聲音、這一句不是他。
    @ViewBuilder private func nameMenu(_ sp: MeetingSpeaker, _ line: MeetingLine) -> some View {
        let others = detail.others(than: sp.id)
        Button(sp.name == nil && !sp.isMe ? "取名字…" : "改名字…") {
            renameText = sp.name ?? ""; renameRemember = false; renameTarget = sp
        }.disabled(!detail.allows("rename"))
        if !sp.isMe && !others.isEmpty {
            Menu("其實是另一位") {
                ForEach(others) { o in Button(o.display) { Task { await library.merge(sp.id, from: sp.display, into: o) } } }
            }.disabled(!detail.allows("merge"))
        }
        if sp.offerRemember {
            Button("記住他的聲音") {
                if let name = sp.name { Task { await library.rename(speaker: sp.id, from: sp.display, to: name, remember: true) } }
                else { renameText = ""; renameRemember = true; renameTarget = sp }
            }.disabled(!detail.allows("rename") && !detail.allows("remember"))
        }
        if !others.isEmpty {
            Menu("這一句不是\(sp.isMe ? "我" : "他")") {
                ForEach(others) { o in Button("是\(o.display)") { Task { await library.move(line, to: o) } } }
            }.disabled(!detail.allows("move"))
        }
        let note = Self.menuNote(detail)
        if !note.isEmpty {
            Divider()
            ForEach(note, id: \.self) { Text($0) }   // 選單裡的 Text 不能點、是灰字
        }
    }

    /// 名字選單最下面那行灰字：舊版場次、或選單裡有不能按的項目時，講一次原因（每個項目不各自重複）。
    /// 引擎的原因句如果有括號（「…才能用（勾待辦、名字與寫法建議）」），括號裡的拆成第二行。
    static func menuNote(_ detail: MeetingDetail) -> [String] {
        let blocked = ["rename", "merge", "move", "remember"].contains { !detail.allows($0) }
        guard detail.kind == "legacy" || blocked,
              let reason = detail.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty else { return [] }
        guard let open = reason.firstIndex(of: "（"), reason.hasSuffix("）") else { return [reason] }
        let head = String(reason[..<open]), inner = String(reason[reason.index(after: open)..<reason.index(before: reason.endIndex)])
        return [head, "（" + inner + "）"].filter { $0 != "（）" && !$0.isEmpty }
    }
}

/// 名字選單的內容（出圖用的靜態版；跟 MeetingTranscriptView.nameMenu 同一組字）。
struct NameMenuPreview: View {
    let speaker: MeetingSpeaker
    let others: [MeetingSpeaker]
    var note: [String] = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 0) {
            item(speaker.name == nil ? "取名字…" : "改名字…", chevron: false, c)
            if !others.isEmpty && !speaker.isMe { item("其實是另一位", chevron: true, c) }
            if speaker.offerRemember { item("記住他的聲音", chevron: false, c) }
            if !others.isEmpty { item(speaker.isMe ? "這一句不是我" : "這一句不是他", chevron: true, c) }
            if !note.isEmpty {
                Rectangle().fill(c.line).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 10)
                ForEach(note, id: \.self) { line in
                    Text(line).font(.system(size: 13)).foregroundStyle(c.faint)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10).padding(.vertical, 2)
                }
            }
        }
        .padding(5)
        .frame(minWidth: 190, alignment: .leading)
        .fixedSize()
        .background(RoundedRectangle(cornerRadius: 8).fill(c.dark ? Color(white: 0.2) : Color(white: 0.98)))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(c.line, lineWidth: 1))
        .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
    }

    private func item(_ text: String, chevron: Bool, _ c: MeetingColors) -> some View {
        HStack { Text(text).font(.system(size: 13)); Spacer(); if chevron { Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(.secondary) } }
            .padding(.horizontal, 10).padding(.vertical, 5)
    }
}

/// 整理中：做到哪一步、已經整理了多久、（估得出來的話）大約還要多久。
struct MeetingProgressView: View {
    let progress: MeetingProgress
    let recording: Bool
    var meetingSeconds: Double? = nil
    var ratio: Double? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = MeetingColors(scheme)
        VStack(alignment: .leading, spacing: 14) {
            Rectangle().fill(c.line).frame(height: 1)
            if recording {
                Text("這場還在錄音").font(.system(size: 16, weight: .medium))
                Text("錄完、整理好，記錄就會出現在這裡。").font(.system(size: 13)).foregroundStyle(.secondary)
            } else {
                Text(Self.headline(progress)).font(.system(size: 16, weight: .medium))
                if !progress.queued, let began = progress.began {
                    TimelineView(.periodic(from: began, by: 15)) { ctx in
                        Text(Self.timing(elapsed: ctx.date.timeIntervalSince(began), meetingSeconds: meetingSeconds, ratio: ratio))
                            .font(.system(size: 13).monospacedDigit())
                    }
                }
                Text(progress.queued ? "前一場整理完就輪到這場。不用開著這一頁，整理好清單會自己更新。"
                                     : "在這台 Mac 上整理，不用開著這一頁；整理好清單會自己更新。")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
                if !progress.steps.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(progress.steps.enumerated()), id: \.offset) { _, step in
                        HStack(spacing: 10) {
                            Group {
                                switch step.state {
                                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(c.green)
                                case .now: ProgressView().controlSize(.small)
                                case .later: Image(systemName: "circle").foregroundStyle(.tertiary)
                                }
                            }.frame(width: 18)
                            Text(step.title).font(.system(size: 14, weight: step.state == .now ? .medium : .regular))
                                .foregroundStyle(step.state == .later ? Color.secondary : c.text)
                            if let detail = step.detail {
                                Text(detail).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.padding(.top, 6)
                }
            }
        }
    }

    /// 排隊中、準備開始（還沒有這一輪的開始時間）、正在整理。
    static func headline(_ progress: MeetingProgress) -> String {
        if progress.queued { return "排隊等整理" }
        return progress.began == nil ? "準備開始整理" : "正在整理這場會議"
    }

    /// 「已經整理了 4 分鐘，大約還要 6 分鐘」；估不出來就只講已經多久。
    static func timing(elapsed: Double, meetingSeconds: Double?, ratio: Double?) -> String {
        let done = "已經整理了 \(MeetingFormat.minutes(max(0, elapsed)))"
        guard let left = MeetingProgress.remaining(meetingSeconds: meetingSeconds, ratio: ratio, elapsed: elapsed) else { return done }
        return done + "，大約還要 \(MeetingFormat.minutes(left))"
    }
}

/// 失敗：一句白話、判斷得出的原因、再試一次；技術紀錄收在「顯示詳細紀錄」裡。
/// 「你記的」按下的時刻（時:分:秒）；沒辦法點的時候用這個，不跟可以點的時間同時出現。
struct MeetingYoursClock: View {
    let clock: String
    var body: some View {
        Text(clock).font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            .accessibilityLabel("在 \(clock) 記的")
    }
}

struct MeetingFailureView: View {
    let failure: MeetingFailure
    let summary: MeetingSummary?
    @ObservedObject var library: MeetingLibrary
    var showLog = false
    @Environment(\.colorScheme) private var scheme
    @State private var expanded = false

    /// 大標：錄太短、中斷這類本來就是白話；其他失敗一律「這場沒有整理成功」。
    static func headline(_ failure: MeetingFailure, status: MeetingStatus?) -> String {
        switch status {
        case .tooShort, .interrupted: return failure.reason
        case .unreadable: return "讀不到這一場"
        default: return "這場沒有整理成功"
        }
    }

    var body: some View {
        let c = MeetingColors(scheme)
        let status = summary?.status
        let technical = status != .tooShort && status != .interrupted
        VStack(alignment: .leading, spacing: 12) {
            Rectangle().fill(c.line).frame(height: 1)
            Text(Self.headline(failure, status: status)).font(.system(size: 16, weight: .medium))
            if technical, let cause = failure.cause {
                Text(cause).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            }
            Text(status == .unreadable ? "這一場的資料夾還在，可以在 Finder 打開看看。" : "錄音檔都還在。")
                .font(.system(size: 13)).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                if failure.movesFile, let summary {
                    // 某個檔壞了：先在 Finder 把它移走，再重新整理
                    Button("在 Finder 顯示") { library.revealSession(summary) }.buttonStyle(.borderedProminent)
                    if summary.status == .failed || failure.offerReprocess { Button("重新整理一次") { library.reprocessSession(summary) } }
                } else {
                    if let summary, summary.status == .failed || failure.offerReprocess {
                        Button("重新整理一次") { library.reprocessSession(summary) }.buttonStyle(.borderedProminent)
                    }
                    if let summary { Button("在 Finder 顯示") { library.revealSession(summary) } }
                }
            }
            if !failure.yours.isEmpty {
                // 整理沒做成，使用者開會時記的照樣列出來（原樣、帶按下的時刻）
                VStack(alignment: .leading, spacing: 8) {
                    Text(MeetingDetail.yoursTitle).font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
                    ForEach(failure.yours) { point in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            MeetingYoursClock(clock: point.clock ?? "").frame(width: 62, alignment: .leading)
                            Text(point.text).font(.system(size: 13)).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(.top, 10)
            }
            if technical && !failure.details.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                DisclosureGroup("顯示詳細紀錄", isExpanded: $expanded) {
                    Text(failure.details).font(.system(size: 11, design: .monospaced)).foregroundStyle(c.text)
                        .textSelection(.enabled)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(c.track))
                        .padding(.top, 6)
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                .padding(.top, 8)
            }
        }
        .onAppear { expanded = showLog }
    }
}
