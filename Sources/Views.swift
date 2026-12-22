import SwiftUI
import AppKit

let ink = Color(red: 0.13, green: 0.16, blue: 0.15)
let accent = Color(red: 0.12, green: 0.40, blue: 0.31)

struct MainView: View {
    @ObservedObject var store: VoiceStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var navigationMotion
    @State private var showAllHistory = false
    @State private var showHistory = false
    @State private var showTextInput = false
    @State private var showSeedRecorder = false
    @State private var showVoiceMaterials = false
    @State private var showPronunciationLearning = false
    @State private var showOriginal = false
    @State private var showLearningDetails = false
    @State private var historySearch = ""
    @State private var vocabularyDraft = ""
    private var filteredEntries: [Entry] {
        let query = historySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.entries }
        return store.entries.filter { $0.polished.localizedCaseInsensitiveContains(query) || $0.raw.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    if let brandImage = BrandAssets.artwork {
                        Image(nsImage: brandImage).resizable().interpolation(.high)
                            .frame(width: 42, height: 42).clipShape(RoundedRectangle(cornerRadius: 10))
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("原聲").font(.system(size: 25, weight: .semibold, design: .rounded))
                        Text("by N").font(.system(size: 11, weight: .medium)).tracking(0.8).foregroundStyle(.secondary)
                    }
                }.padding(.bottom, 30).padding(.top, 20)
                ForEach([("輸入", "waveform"), ("會議", "person.2"), ("我的語氣", "text.quote"), ("聲音工作室", "play.square"), ("設定", "slider.horizontal.3")], id: \.0) { title, icon in
                    Button { withAnimation(reduceMotion ? nil : .spring(response: 0.30, dampingFraction: 0.9)) { store.section = title } } label: {
                        HStack(spacing: 12) {
                            Image(systemName: icon).frame(width: 20)
                            Text(title).font(.system(size: 14, weight: store.section == title ? .semibold : .regular)).lineLimit(1)
                            Spacer()
                        }.padding(.horizontal, 13).padding(.vertical, 12)
                            .background {
                                if store.section == title {
                                    RoundedRectangle(cornerRadius: 8).fill(accent.opacity(0.10))
                                        .matchedGeometryEffect(id: "selected-section", in: navigationMotion)
                                }
                            }
                            .foregroundStyle(store.section == title ? accent : ink.opacity(0.7))
                    }.buttonStyle(.plain)
                }
                Spacer()
                HStack(spacing: 6) { Image(systemName: "lock.shield"); Text("只在這台 Mac") }.font(.system(size: 12)).foregroundStyle(.secondary)
                Text("\(store.effectiveShortcut.label)\n開始 / 結束口述").font(.system(size: 12)).lineSpacing(5).foregroundStyle(.secondary).padding(.top, 8)
            }.padding(22).frame(width: 202).background(Color(red: 0.964, green: 0.97, blue: 0.966))
            Rectangle().fill(Color.black.opacity(0.07)).frame(width: 1)
            VStack(spacing: 0) {
                if store.section == "會議" {
                    // 會議頁自己管捲動（清單、逐字稿各自捲），不放進外層的 ScrollView
                    MeetingSectionView(library: store.meetingLibrary, meeting: store.meeting)
                } else {
                ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 25) {
                        switch store.section {
                        case "我的語氣": learning
                        case "聲音工作室": studio
                        case "設定": settings
                        default: input
                        }
                    }.padding(34).frame(maxWidth: .infinity, alignment: .leading)
                        .id("section-top")
                }
                .onChange(of: store.section) { _, _ in scroll.scrollTo("section-top", anchor: .top) }
                .onChange(of: store.currentEntry?.id) { _, _ in
                    if store.section == "輸入" { scroll.scrollTo("prepared-text", anchor: .top) }
                }
                }
                }
                Divider()
                HStack(spacing: 10) {
                    if store.stage == .working { ProgressView().controlSize(.small) }
                    Circle().fill(store.stage == .recording ? .red : accent).frame(width: 6, height: 6)
                    Text(store.status).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                    Spacer()
                    if store.hasUnsavedHistory { Button("重試儲存") { store.retryHistorySave() } }
                    if store.busy { Button("取消") { store.cancel() }.buttonStyle(.borderless) }
                }.padding(.horizontal, 24).padding(.vertical, 14).frame(minHeight: 48)
            }.background(.white)
        }
        .foregroundStyle(ink).tint(accent).frame(minWidth: 900, minHeight: 680)
        .preferredColorScheme(.light)
        .alert("這一步需要處理", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
            Button("知道了", role: .cancel) { store.error = nil }
        } message: { Text(store.error ?? "") }
        .sheet(isPresented: $showSeedRecorder) { SeedRecordingView(store: store) }
    }

    private func header(_ eyebrow: String, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(eyebrow).font(.system(size: 11, weight: .semibold)).tracking(2).foregroundStyle(accent)
            Text(title).font(.system(size: 28, weight: .semibold)).tracking(-0.5)
            Text(detail).font(.system(size: 13)).lineSpacing(4).foregroundStyle(.secondary)
        }
    }

    private var input: some View {
        VStack(alignment: .leading, spacing: 24) {
            VoiceHome(store: store)
            HStack {
                Text("說完直接出現在游標處；這裡用來回顧、修正或取回。").font(.system(size: 13)).foregroundStyle(.secondary)
                Spacer()
                Button("匯入音檔") { store.importAudio() }.buttonStyle(.plain).font(.system(size: 12)).disabled(store.busy)
            }
            DisclosureGroup("直接貼文字整理", isExpanded: $showTextInput) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("整理方式", selection: $store.mode) {
                    Text("日常輸入").tag("dictation")
                    Text("內容草稿").tag("content")
                }.pickerStyle(.segmented).frame(width: 210).disabled(store.busy).padding(.top, 10)
                HStack { Text("原話").font(.system(size: 13, weight: .semibold)); Spacer(); Text("原文一直留著").font(.caption).foregroundStyle(.secondary) }
                editor($store.raw, placeholder: "例如：其實我想先把客人的問題弄清楚，再決定要做什麼內容。", height: 125)
                HStack {
                    Text(store.mode == "dictation" ? "去贅詞、補標點，保留原意。" : "整理段落與節奏，保留原本的觀點和例子。")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("整理文字") { store.polishText() }.buttonStyle(.borderedProminent)
                        .disabled(store.busy || store.raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            }.font(.system(size: 13))
            if !store.output.isEmpty || !store.generated.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("準備好的文字").font(.system(size: 18, weight: .medium)); Spacer()
                    if let audio = store.currentEntry?.audio {
                        Button { store.play(audio) } label: { Label("聽原音", systemImage: "play.circle") }
                            .font(.caption).disabled(store.busy)
                    }
                }
                editor(Binding(get: { store.output }, set: { store.editOutput($0) }), placeholder: "整理後會出現在這裡。你可以繼續改，改到像自己。", height: 150)
                DisclosureGroup("對照原話", isExpanded: $showOriginal) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(store.raw).font(.system(size: 13)).foregroundStyle(.secondary)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        Button("還原原話") { store.restoreOriginal() }.font(.caption)
                            .disabled(store.busy || store.hasUnsavedHistory || store.output == store.raw)
                    }.padding(.vertical, 8)
                }.font(.caption)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: store.automaticLearning ? "checkmark.circle" : "pause.circle").foregroundStyle(accent)
                    Text(store.learningNote).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("查看") { store.section = "我的語氣" }.font(.caption)
                }
                HStack {
                    Button("也記住整段語氣") { store.learn() }
                        .disabled(store.busy || store.output == store.generated || store.generated.isEmpty || store.output.isEmpty)
                    Spacer()
                    Button { store.narration = store.output; store.section = "聲音工作室" } label: { Label("做成旁白", systemImage: "waveform") }.disabled(store.output.isEmpty || store.busy)
                    Button { store.copyOutput() } label: { Label("複製", systemImage: "doc.on.doc") }.disabled(store.output.isEmpty)
                    Button("帶到其他 App") { store.showPastePalette() }
                        .disabled(store.output.isEmpty || store.busy || store.hasUnsavedHistory)
                        .help("平常說完會直接輸入到游標處；這裡是補救用。")
                }
            }.id("prepared-text")
            }
            if !store.entries.isEmpty {
                Divider().padding(.top, 6)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("最近的輸入").font(.system(size: 15, weight: .semibold))
                    Text("\(store.entries.count) 筆").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    TextField("搜尋說過的話", text: $historySearch).textFieldStyle(.roundedBorder).frame(width: 220)
                }
                let shown = filteredEntries
                if shown.isEmpty { Text("沒有符合的紀錄。").font(.system(size: 13)).foregroundStyle(.secondary) }
                ForEach(shown.prefix(showAllHistory ? shown.count : 8)) { entry in
                    Button { if entry.isFailedRecording { store.retryRecording(entry) } else { store.load(entry) } } label: {
                        HStack(alignment: .top) {
                            Text(entry.isFailedRecording ? "錄音已保留，按這裡重新辨識" : entry.polished).font(.system(size: 13)).lineLimit(2).multilineTextAlignment(.leading)
                            Spacer()
                            VStack(alignment: .trailing, spacing: 3) {
                                Text(entry.date, format: .dateTime.month().day())
                                Text(entry.date, style: .time)
                                if let tag = entryTag(entry.source) { Text(tag).foregroundStyle(accent) }
                            }.font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                    }.buttonStyle(.plain).disabled(store.busy)
                        .contextMenu {
                            if let audio = entry.audio { Button("顯示原始錄音") { store.reveal(audio) } }
                            Button("移除紀錄，錄音移至垃圾桶") { store.removeEntry(entry) }
                        }
                }
                HStack {
                    if shown.count > 8 { Button(showAllHistory ? "收起" : "顯示全部 \(shown.count) 筆") { showAllHistory.toggle() }.font(.caption) }
                    Spacer()
                    Menu("管理紀錄") {
                        ForEach(store.entries) { entry in
                            Button("移除：" + (entry.raw.isEmpty ? "待重新辨識的錄音" : String(entry.raw.prefix(24)))) { store.removeEntry(entry) }
                        }
                    }.font(.caption).fixedSize().disabled(store.busy)
                }
            }
        }
    }

    private var learning: some View {
        VStack(alignment: .leading, spacing: 22) {
            header("慢慢更像你", "原聲記住的你。", "常用的名字、你改過的字、你認可的語氣，都看得到，也能忘記。")
            HStack(alignment: .top, spacing: 40) {
                memoryCount(store.automaticLearningAvailable ? "\(store.automaticTerms.count)" : "—", "從修改學到的詞")
                memoryCount("\(store.learnedCount)", "你確認的語氣範例")
                if let sources = writingSources {
                    memoryCount("\(sources.filter { $0["available"] as? Bool == true }.count) / \(sources.count)", "筆記裡的寫作範例")
                }
            }.padding(.vertical, 8)
            Toggle("自動記住用詞修改", isOn: $store.automaticLearning)
                .onChange(of: store.automaticLearning) { _, _ in store.saveAutomaticLearningPreference() }
            Text(store.learningNote).font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(4)
            DisclosureGroup("怎麼學、哪些不會記住", isExpanded: $showLearningDetails) {
                Text("貼回後只留意原欄位中的這一段，最多 3 分鐘；切換 App 時暫停，回來後可接續。確認的專名會記進字庫；部分短詞修改只在相同前後文套用。整段改寫不自動變成語氣範例，還原原話也不算用詞偏好。")
                    .font(.caption).foregroundStyle(.secondary).lineSpacing(4).padding(.top, 6)
            }.font(.caption)
            Divider()
            if !store.automaticTerms.isEmpty {
                Text("下次口述會套用").font(.system(size: 15, weight: .semibold))
                ForEach(store.automaticTerms) { term in
                    HStack(spacing: 12) {
                        Text(term.before).foregroundStyle(.secondary)
                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(.tertiary)
                        Text(term.after).fontWeight(.medium)
                        Spacer()
                        Text(term.contextual ? "相同前後文才套用" : "已記住").font(.caption).foregroundStyle(accent)
                    }.font(.system(size: 14))
                }
            } else {
                Text(store.automaticLearningAvailable ? "下次改字時，這裡會留下紀錄。" : "正在讀取用詞記憶…")
                    .font(.system(size: 14)).foregroundStyle(.secondary)
            }
            if !store.automaticEdits.isEmpty {
                DisclosureGroup("修改紀錄 · \(store.automaticEdits.count) 筆") {
                    ForEach(store.automaticEdits) { edit in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text(edit.app + " · 觀察到的修改").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                if edit.terms.contains(where: { $0.state == "candidate" }) {
                                    Button("記住這個詞") { store.acceptAutomaticTerm(edit) }.font(.caption).disabled(store.busy)
                                }
                                Button("忘記") { store.forgetAutomaticEdit(edit) }.font(.caption).disabled(store.busy)
                            }
                            Text(edit.before).foregroundStyle(.secondary)
                            Text(edit.after)
                            if edit.terms.contains(where: { $0.state == "conflict" }) {
                                Text("曾出現不同改法，暫不自動套用。").font(.caption).foregroundStyle(.secondary)
                            } else if edit.terms.contains(where: { $0.state == "candidate" }) {
                                Text("再遇到同樣的修正會核對；也可以直接記住。").font(.caption).foregroundStyle(.secondary)
                            } else if edit.terms.isEmpty {
                                Text("已留下修改，沒有轉成全域替換規則。").font(.caption).foregroundStyle(.secondary)
                            }
                        }.font(.system(size: 13)).textSelection(.enabled).padding(.vertical, 12)
                        Divider()
                    }
                }
            }
            if let words = store.engineStatus["vocabulary_terms"] as? [String] {
                DisclosureGroup("字庫 · \(words.count) 個名稱") {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(words.joined(separator: "　·　")).font(.system(size: 13)).lineSpacing(6)
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: 8) {
                            TextField("加入名稱；一次貼多個用逗號或換行分開，Typeless 的字典貼過來也行", text: $vocabularyDraft)
                                .textFieldStyle(.roundedBorder).onSubmit { submitVocabulary() }
                            Button("加入") { submitVocabulary() }
                                .disabled(vocabularyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        HStack(spacing: 12) {
                            if let personal = store.engineStatus["personal_terms"] as? [String], !personal.isEmpty {
                                Menu("移除自己加的名稱") {
                                    ForEach(personal, id: \.self) { term in Button(term) { store.removeVocabulary(term) } }
                                }.font(.caption).fixedSize()
                            }
                            if !store.vocabularyNote.isEmpty { Text(store.vocabularyNote).font(.caption).foregroundStyle(.secondary) }
                        }
                        Text("字庫裡的名稱會以你寫的拼法出現在辨識結果；想暫時不用就移除。")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.top, 10)
                }
            }
            if !store.learnedEdits.isEmpty {
                DisclosureGroup("你確認的語氣範例") {
                    ForEach(store.learnedEdits) { edit in
                        VStack(alignment: .leading, spacing: 8) {
                            Text("原稿：" + edit.before).foregroundStyle(.secondary)
                            Text("你改成：" + edit.after)
                            Button("忘記這筆") { store.forget(edit) }.font(.caption).disabled(store.busy)
                        }.font(.system(size: 13)).textSelection(.enabled).padding(.vertical, 10)
                    }
                }
            }
            if let sources = writingSources {
                DisclosureGroup("自己的筆記資料夾提供的背景") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(sources.enumerated()), id: \.offset) { _, source in
                            HStack {
                                Text(writingSourceTitle(source))
                                Spacer()
                                Text(source["available"] as? Bool == true ? "已讀取" : "未取得").foregroundStyle(.secondary)
                            }.font(.system(size: 13))
                        }
                        Text("只讀你指定的幾份寫作範例，內容草稿會參考；筆記資料夾裡的其他檔案不會讀入。")
                            .font(.caption).foregroundStyle(.secondary).lineSpacing(4)
                    }.padding(.top, 10)
                }
            }
            Divider()
            HStack {
                if writingSources != nil {
                    Button("重新讀取寫作範例") { Task { await store.refreshStatus() } }.disabled(store.busy)
                }
                Button("匯出語氣包") { store.exportProfile() }.disabled(store.busy)
                Spacer()
                Button("查看本機資料") { store.reveal(store.data.path) }
            }
            Text("原聲記住的是可追溯的用詞與範例；不會把 AI 自己寫的稿當成你，也沒有在背景訓練模型。")
                .font(.caption).foregroundStyle(.secondary).lineSpacing(4)
        }
    }

    private func memoryCount(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(value).font(.system(size: 32, weight: .light, design: .rounded))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    /// 個人設定有指定寫作範例時才有內容；沒設定就整段不顯示。
    private var writingSources: [[String: Any]]? {
        guard let sources = store.engineStatus["writing_sources"] as? [[String: Any]], !sources.isEmpty else { return nil }
        return sources
    }

    private func writingSourceTitle(_ source: [String: Any]) -> String {
        if let title = source["title"] as? String, !title.isEmpty { return title }
        return URL(fileURLWithPath: source["path"] as? String ?? "").lastPathComponent
    }

    private var studio: some View {
        VStack(alignment: .leading, spacing: 22) {
            header("聲音素材", "平常說話，也在累積。", "日常口述會在本機初篩片段。選好你認可的參考音後，就能製作旁白。")
            pronunciationLearning
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text(store.voiceBankAvailable == true ? "\(store.voiceClips.count) 段候選 · \(Int(store.voiceBankSeconds)) 秒" :
                        (store.voiceBankAvailable == false ? "素材暫時無法讀取" : "正在讀取聲音素材…"))
                        .font(.system(size: 16, weight: .medium))
                    Text(store.voiceBankNote).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("錄一段開場素材") { showSeedRecorder = true }.buttonStyle(.borderedProminent).disabled(store.busy)
            }
            DisclosureGroup("查看自動初篩片段", isExpanded: $showVoiceMaterials) {
                if store.voiceClips.isEmpty {
                    Text("照平常方式口述即可；清楚且長度合適的片段會出現在這裡。")
                        .font(.caption).foregroundStyle(.secondary).padding(.vertical, 10)
                }
                ForEach(store.voiceClips.prefix(20)) { clip in
                    HStack(spacing: 12) {
                        Text(clip.text).font(.system(size: 12)).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        Text("\(Int(clip.duration)) 秒").font(.caption).foregroundStyle(.secondary)
                        Button("試聽") { store.play(clip.path) }.disabled(store.busy)
                        Button("用作參考") { store.useClip(clip) }.disabled(store.busy)
                    }.padding(.vertical, 7)
                }
                Text("這是音量、爆音、停頓與辨識信心的初篩，尚未驗證單一說話者。刪除來源紀錄時，衍生片段也會一起移除。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            HStack {
                Text("參考聲音").font(.system(size: 13, weight: .semibold)); Spacer()
                Button("選擇我的錄音") { store.importAudio(asReference: true) }.disabled(store.busy)
            }
            if store.referenceAudio.isEmpty {
                Text("還沒有參考聲音。也可以從下方選用剛才的口述錄音。")
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            } else {
                HStack {
                    Image(systemName: "waveform").foregroundStyle(accent)
                    Text(URL(fileURLWithPath: store.referenceAudio).lastPathComponent).font(.system(size: 12)).lineLimit(1)
                    Spacer(); Button("試聽原音") { store.play(store.referenceAudio) }
                }.padding(12).background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
            if !store.sampleEntries.isEmpty {
                Menu("從短篇口述紀錄選一段") {
                    ForEach(store.sampleEntries.filter { $0.source != "voice_seed" }.prefix(20)) { entry in
                        Button(String(entry.raw.prefix(35))) { store.useSample(entry) }
                    }
                }.disabled(store.busy)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("這段錄音實際說了什麼").font(.system(size: 13, weight: .semibold))
                editor($store.referenceText, placeholder: "先核對逐字稿。錯字會影響聲音生成。", height: 80)
            }
            Divider()
            if let preferences = store.engineStatus["pronunciation_preferences"] as? [String: Any] {
                if let warning = preferences["warning"] as? String {
                    Text(warning).font(.caption).foregroundStyle(.secondary)
                }
                let rules = preferences["rules"] as? [[String: Any]] ?? []
                if !rules.isEmpty || preferences["warning"] is String {
                    Toggle("套用我的發音偏好", isOn: $store.usePronunciationPreferences)
                        .onChange(of: store.usePronunciationPreferences) { _, _ in store.savePronunciationPreference() }
                        .disabled(store.busy)
                    Text(rules.compactMap { row -> String? in
                        guard let word = row["word"] as? String, let reading = row["expected_zhuyin"] as? String else { return nil }
                        return "\(word)　\(reading)"
                    }.joined(separator: "\n")).font(.system(size: 12)).lineSpacing(5).foregroundStyle(.secondary)
                    Text("只調整旁白讀法，原稿文字不變。可以隨時關閉。").font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack { Text("要製作的旁白").font(.system(size: 13, weight: .semibold)); Spacer(); Text("先用短句試聽").font(.caption).foregroundStyle(.secondary) }
                editor($store.narration, placeholder: "把你要說的內容放在這裡。", height: 135)
                HStack {
                    Text("參考錄音建議 5–20 秒，單人、自然、沒有音樂。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("製作旁白") { store.synthesize() }.buttonStyle(.borderedProminent)
                        .disabled(store.busy || store.referenceAudio.isEmpty || store.referenceText.isEmpty || store.narration.isEmpty)
                }
            }
            if !store.narrationFile.isEmpty {
                HStack {
                    Image(systemName: "checkmark.circle").foregroundStyle(accent)
                    Text("旁白已完成").font(.system(size: 14, weight: .medium))
                    Spacer()
                    Button("試聽") { store.play(store.narrationFile) }
                    Button("顯示 WAV 檔") { store.reveal(store.narrationFile) }
                }.padding(16).background(accent.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }
            Text("聲線相似度與台灣口音需要你試聽判斷。保留錄音不等於模型已完成訓練。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var pronunciationLearning: some View {
        VStack(alignment: .leading, spacing: 10) {
            DisclosureGroup(isExpanded: $showPronunciationLearning) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("字典讀音、連讀變調和個人習慣分開看。這裡從原音逐字稿找出可比較的片段，還不代表已確認你的讀音。")
                        .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
                    if let warning = store.pronunciationLearningWarning {
                        Text(warning).font(.caption).foregroundStyle(.secondary)
                    }
                    if store.pronunciationObservations.isEmpty {
                        Text("照平常方式說就好。遇到適合比較的詞，原聲會從保留的錄音整理到這裡。")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    ForEach(store.pronunciationObservations) { observation in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(observation.word).font(.system(size: 14, weight: .medium))
                                Text("\(observation.sourceCount) 次錄音 · \(observation.clipCount) 段素材")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("聽原音片段") { store.playPronunciationEvidence(observation) }
                                .font(.caption).disabled(store.busy)
                        }.padding(.vertical, 3)
                    }
                    if store.pronunciationCatalogCount > 0 {
                        Text("參照 \(store.pronunciationCatalogCount) 項台灣讀法情境；素材只留本機，不會自動更換你已選好的聲音。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.top, 12)
            } label: {
                Text(store.pronunciationObservations.isEmpty ? "你的讀法，從日常累積" : "已找到 \(store.pronunciationObservations.count) 項讀法素材")
                    .font(.system(size: 14, weight: .medium))
            }
        }.padding(.vertical, 4)
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 24) {
            header("設定", "照你的習慣說話。", "快捷鍵、口述方式、提示音與儲存空間都在這裡。你的話留在這台 Mac。")
            Text("原聲 by N · \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "開發版")")
                .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("installed-version")
            ShortcutSettings(store: store)
            VStack(alignment: .leading, spacing: 10) {
                settingRow("翻譯口述", store.effectiveShortcut.translateLabel)
                settingRow("問答口述", store.effectiveShortcut.askLabel)
                settingRow("整理口述", store.effectiveShortcut.rewriteLabel)
                settingRow("會議錄音", store.effectiveShortcut.meetingLabel.isEmpty ? "會議頁的「開始錄會議」或選單列" : store.effectiveShortcut.meetingLabel)
                settingRow("再貼一次最近的文字", "⌃ ⌘ V")
                Text(store.effectiveShortcut.functionKey ? "fn 和 ⌥ 一起點一下是整理成書面，和 ⇧ 一起點是翻譯，和空白鍵一起點是問答；不用按住，說完再點一下 fn。說到一半才想到，也可以按著 fn 補點一下。會議錄音是連按兩下右邊的 ⌘（左邊的不算），結束也一樣；鍵盤沒有右 ⌘ 就從選單列開始與結束。" : "在主快捷鍵上多按 ⇧ 是翻譯，多按 ⌘ 是問答。會議錄音從選單列開始與結束。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if store.typelessRunning && store.effectiveShortcut.functionKey {
                Label("Typeless 還開著，fn 鍵會兩邊同時觸發。要換用原聲，先結束 Typeless。", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Divider()
            Text("口述").font(.system(size: 14, weight: .semibold))
            Toggle("結束口述後，直接輸入到游標處", isOn: $store.autoPaste)
                .onChange(of: store.autoPaste) { _, value in UserDefaults.standard.set(value, forKey: "autoPaste") }
            Picker("翻譯口述翻成", selection: $store.translateTarget) {
                ForEach(translateTargets, id: \.0) { code, name in Text(name).tag(code) }
            }.frame(width: 280).onChange(of: store.translateTarget) { _, _ in store.saveTranslateTarget() }
            Picker("問答口述交給", selection: $store.askProvider) {
                Text("這台 Mac 的小模型").tag("local")
                Text("我的 Claude Code").tag("claude")
            }.frame(width: 320).onChange(of: store.askProvider) { _, _ in store.saveAskProvider() }
            Text(store.askProvider == "claude"
                 ? (ClaudeAssistant.available ? "用你自己的 Claude 訂閱回答。問題與選取的文字會送到 Claude；其他口述仍只在本機。" : "這台 Mac 找不到 Claude Code 指令，問答會失敗；請先安裝，或改回這台 Mac。")
                 : "答案由本機模型產生，適合改寫、翻譯、簡短問題。複雜問題可改交給 Claude Code。")
                .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
            Text("整理口述會用較大的本機模型把口述改寫成通順書面，第一次用要先下載模型（約 2.3 GB）；一般口述只拿掉贅詞、不改字。半分鐘內的口述整理得比較好；一分鐘以上的長口述，本機模型多半只分段和小修。")
                .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
            Toggle("邊說邊辨識", isOn: $store.streamWhileSpeaking)
                .onChange(of: store.streamWhileSpeaking) { _, _ in store.saveStreamPreference() }
            Text("說話當下就先辨識，停下來幾乎不用等；長口述差別最明顯。中途有一小段聽不清楚時，會改回說完再整段辨識，不會掉字。")
                .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
            Divider()
            Text("會議").font(.system(size: 14, weight: .semibold))
            Toggle(MeetingLiveSwitch.settingsTitle, isOn: $store.meetingLiveEnabled)
                .onChange(of: store.meetingLiveEnabled) { _, _ in store.saveMeetingLivePreference() }
            Text(MeetingLiveSwitch.settingsNote(smallMemory: store.meetingLiveSmallMemory))
                .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
            MeetingAudioCleanupSetting()
            Divider()
            Text("提示").font(.system(size: 14, weight: .semibold))
            Toggle("開始與結束時播放輕聲提示音", isOn: $store.playSounds)
                .onChange(of: store.playSounds) { _, _ in store.saveSoundPreference() }
            Toggle("口述時先把其他聲音靜音，說完恢復", isOn: $store.muteOthersWhileRecording)
                .onChange(of: store.muteOthersWhileRecording) { _, _ in store.saveMutePreference() }
            Divider()
            Text("系統").font(.system(size: 14, weight: .semibold))
            Toggle("登入 Mac 時自動開啟原聲", isOn: Binding(get: { store.launchAtLogin }, set: { store.setLaunchAtLogin($0) }))
            Toggle("在 Dock 顯示原聲", isOn: $store.showInDock)
                .onChange(of: store.showInDock) { _, _ in store.applyDockPreference() }
            settingRow("貼到其他 App", NativePaste.trusted ? "輔助使用權限已開啟" : "待開啟輔助使用權限")
            Button("開啟輔助使用設定") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            }
            Text(NativePaste.trusted ? "已啟用。只會貼進原本的輸入欄位，不會替你送出訊息。" : "允許輔助使用後，就能貼回原本的輸入欄位，fn 鍵也才接得到。原聲不會替你送出訊息。")
                .font(.caption).foregroundStyle(.secondary)
            if let summary = store.typelessSummary {
                Divider()
                Text("從 Typeless 搬家").font(.system(size: 14, weight: .semibold))
                Text(TypelessImport.describe(summary)).font(.system(size: 13))
                HStack(spacing: 12) {
                    Button(summary.remaining > 0 ? "把 \(summary.remaining) 筆口述搬進來" : summary.settingsToApply > 0 ? "套用 Typeless 的 \(summary.settingsToApply) 項設定" : "都搬好了") {
                        store.importFromTypeless()
                    }.disabled((summary.remaining == 0 && summary.settingsToApply == 0) || store.busy)
                    if summary.imported > 0 {
                        Button("移除搬來的 \(summary.imported) 筆") { store.removeTypelessImports() }.disabled(store.busy)
                    }
                }
                Text("只讀 Typeless 留在這台 Mac 的檔案，不會改它。字典存在 Typeless 的雲端：打開它的字典頁複製名稱，貼進「原聲記住的你」的字庫就好。錄音是 .ogg 檔，留在原處沒搬。")
                    .font(.caption).foregroundStyle(.secondary).lineSpacing(3)
            }
            Divider()
            Text("聲音素材").font(.system(size: 14, weight: .semibold))
            Toggle("保留口述錄音，累積自己的聲音素材", isOn: $store.keepAudio)
                .onChange(of: store.keepAudio) { _, value in UserDefaults.standard.set(value, forKey: "keepAudio") }
                .disabled(store.busy)
            Toggle("自動初篩日常錄音，留下適合的片段", isOn: $store.autoCurate)
                .onChange(of: store.autoCurate) { _, value in UserDefaults.standard.set(value, forKey: "autoCurate") }
                .disabled(store.busy || !store.keepAudio)
            Text("只整理你主動開始、且選擇保留的錄音。初篩片段最多 120 段或 30 分鐘；關閉只影響之後的口述。不會偷偷改換已確認的聲音或自動訓練模型。")
                .font(.caption).foregroundStyle(.secondary)
            settingRow("錄音、片段與旁白", store.storage.complete ? VoiceStorageSnapshot.display(store.storage.audioBytes) : "部分資料無法讀取")
            if let free = store.storage.freeBytes { settingRow("Mac 可用空間", VoiceStorageSnapshot.display(free)) }
            Picker("素材預算", selection: $store.audioBudgetGiB) {
                ForEach([1, 2, 5, 10], id: \.self) { size in Text("\(size) GB").tag(size) }
            }.onChange(of: store.audioBudgetGiB) { _, _ in store.saveAudioBudget() }.disabled(store.busy)
            Text("接近預算時，自動暫停累積新錄音，口述仍可轉成文字。既有原音、選好的聲音與文字都保留。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("更新空間") { store.refreshStorage() }.disabled(store.busy)
                Button("查看聲音檔案") { store.reveal(store.data.path) }
            }
            Divider()
            Text("本機引擎").font(.system(size: 14, weight: .semibold))
            if let models = store.engineStatus["models"] as? [[String: Any]] {
                ForEach(Array(models.enumerated()), id: \.offset) { _, model in
                    HStack { Text(model["label"] as? String ?? model["role"] as? String ?? "本機模型").font(.caption); Spacer(); Text(modelDescription(model)).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                }
            } else { Text("正在檢查模型…").font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("重新檢查") { Task { await store.refreshStatus() } }.disabled(store.busy)
                Button("開啟資料夾") { store.reveal(store.data.path) }
                Button("開啟專案") { store.reveal(store.root.path) }
            }
            Text("本機資料與來源可查看；離開原聲時，模型程序會一起停止。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("原聲 by N").font(.system(size: 14, weight: .semibold))
            HStack {
                Button("請 N 喝一杯") { NSWorkspace.shared.open(URL(string: "https://nelsen0717.github.io/ownvoice-by-n/#coffee")!) }
                Button("告訴 N 你的想法") { NSWorkspace.shared.open(URL(string: "https://github.com/Nelsen0717/ownvoice-by-n/issues")!) }
            }
            Text("自己用免費。這兩顆按鈕會用瀏覽器打開網頁，原聲不會附上任何內容。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func modelDescription(_ value: Any?) -> String {
        if let object = value as? [String: Any] {
            let ready = object["available"] as? Bool ?? object["ready"] as? Bool ?? false
            return ready ? "已下載 · 本機可用" : "模型尚未備妥"
        }
        return String(describing: value ?? "未取得")
    }
    private func submitVocabulary() {
        let text = vocabularyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        store.addVocabulary(text)
        vocabularyDraft = ""
    }
    private func entryTag(_ source: String) -> String? {
        switch source {
        case "translate": return "翻譯"
        case "ask": return "問答"
        case "typeless": return "Typeless"
        case "typeless_translate": return "Typeless 翻譯"
        case "typeless_ask": return "Typeless 問答"
        default: return nil
        }
    }
    private func settingRow(_ title: String, _ value: String) -> some View {
        HStack { Text(title).font(.system(size: 13, weight: .medium)); Spacer(); Text(value).font(.system(size: 13)).foregroundStyle(.secondary) }
    }
    private func explain(_ num: String, _ title: String, _ body: String) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Text(num).font(.system(size: 12, design: .monospaced)).foregroundStyle(accent).padding(.top, 3)
            VStack(alignment: .leading, spacing: 7) { Text(title).font(.system(size: 15, weight: .medium)); Text(body).font(.system(size: 13)).foregroundStyle(.secondary).lineSpacing(5) }
        }
    }
    private func editor(_ binding: Binding<String>, placeholder: String, height: CGFloat) -> some View {
        ZStack(alignment: .topLeading) {
            if binding.wrappedValue.isEmpty { Text(placeholder).font(.system(size: 14)).foregroundStyle(.tertiary).padding(.horizontal, 13).padding(.top, 12).allowsHitTesting(false) }
            TextEditor(text: binding).font(.system(size: 14)).lineSpacing(5).scrollContentBackground(.hidden)
                .padding(7).disabled(store.busy)
        }.frame(height: height).background(Color.white)
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.black.opacity(0.13), lineWidth: 1))
    }
}

struct MeterView: View {
    var level: Float
    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<15) { index in
                Capsule().fill(accent.opacity(Float(index) / 15 < level ? 0.95 : 0.15))
                    .frame(width: 3, height: CGFloat(8 + (7 - abs(index - 7)) * 3))
            }
        }.animation(.easeOut(duration: 0.08), value: level)
    }
}
