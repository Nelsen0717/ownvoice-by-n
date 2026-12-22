import SwiftUI

/// 這一場是「會議」還是「一個人講」（課、演講、試講）。寫在該場 session.json 的 kind，整理時照它：一個人講不列要做的事。
enum MeetingKind: String, CaseIterable, Identifiable {
    case meeting, talk
    var id: String { rawValue }

    var title: String { self == .meeting ? "會議" : "一個人講" }
    /// 選的時候旁邊那句白話。
    var explain: String {
        self == .meeting ? "幾個人開會：整理重點，也列出要做的事。" : "上課、演講、試講：只整理重點，不列要做的事。"
    }

    /// 讀該場 session.json 的 kind；沒有、讀不到、或不是這兩種，都當「會議」。
    nonisolated static func read(_ folder: URL) -> MeetingKind {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("session.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let raw = obj["kind"] as? String, let kind = MeetingKind(rawValue: raw) else { return .meeting }
        return kind
    }

    /// 會議頁上選的種類記在資料目錄的這個檔：內容只有 meeting 或 talk，不存名字、不存會議內容。
    nonisolated static func choiceFile(data: URL) -> URL { data.appendingPathComponent("meeting-next-kind") }

    nonisolated static func loadChoice(data: URL) -> MeetingKind {
        guard let raw = try? String(contentsOf: choiceFile(data: data), encoding: .utf8),
              let kind = MeetingKind(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return .meeting }
        return kind
    }

    nonisolated static func saveChoice(_ kind: MeetingKind, data: URL) {
        let url = choiceFile(data: data)
        try? FileManager.default.createDirectory(at: data, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? Data(kind.rawValue.utf8).write(to: url, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// 記下種類是使用者會後自己定的（session.json 多一個 kind_confirmed: true，其他欄位原樣）。還在錄或讀不到就不寫。
    nonisolated static func confirm(_ folder: URL) -> Bool {
        let url = folder.appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: url),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["state"] as? String) != "recording" else { return false }
        if obj["kind_confirmed"] as? Bool == true { return true }
        obj["kind_confirmed"] = true
        guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return false }
        do { try out.write(to: url, options: .atomic) } catch { return false }
        return true
    }

    /// 會後改種類：只動 session.json 的 kind，其他欄位原樣。還在錄（state 是 recording）或讀不到就不改，回傳 false。
    nonisolated static func write(_ kind: MeetingKind, to folder: URL) -> Bool {
        let url = folder.appendingPathComponent("session.json")
        guard let data = try? Data(contentsOf: url),
              var obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["state"] as? String) != "recording" else { return false }
        obj["kind"] = kind.rawValue
        guard let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return false }
        do { try out.write(to: url, options: .atomic) } catch { return false }
        return true
    }
}

/// 要一場重新整理時實際發生的事：排進去了、本來就在排隊、正在整理、正在錄。
enum MeetingReprocess: Equatable { case queued, alreadyQueued, processing, recording }

/// 會議頁上那顆按鈕現在該長什麼樣子：只看錄音的狀態算出來（主視窗關掉再打開，看到的一樣）。
struct MeetingStartState: Equatable {
    /// 按鈕上的字。
    let title: String
    /// 按鈕旁邊的第一行：沒在錄時是空的（改放種類選擇），錄音中是「已經錄了 12:34」。
    let status: String
    /// 小字說明：怎麼開始或結束（快捷鍵、選單列）。
    let howTo: String
    let recording: Bool
    /// 沒在錄的時候才能選這一場是什麼。
    let picksKind: Bool
    /// 正在開始或結束：按鈕照樣可以按（會講「稍等一下」），但看起來是在忙。
    let busy: Bool
    /// 上一場還在整理時的一句話；沒有就是 nil。
    let processing: String?
    /// 連點太快被擋下：按鈕上短暫顯示「稍等一下」。
    var held = false

    static func make(phase: MeetingController.Phase, elapsed: TimeInterval, kind: MeetingKind?, processing: Bool,
                     queued: Int, hint: String, held: Bool = false) -> MeetingStartState {
        var state = base(phase: phase, elapsed: elapsed, kind: kind, processing: processing, queued: queued, hint: hint)
        if held && !state.busy { state = MeetingStartState(title: "稍等一下", status: state.status, howTo: state.howTo,
                                                          recording: state.recording, picksKind: state.picksKind, busy: false,
                                                          processing: state.processing, held: true) }
        return state
    }

    private static func base(phase: MeetingController.Phase, elapsed: TimeInterval, kind: MeetingKind?, processing: Bool,
                             queued: Int, hint: String) -> MeetingStartState {
        let processingLine: String? = processing
            ? "上一場的記錄正在整理" + (queued > 0 ? "（還有 \(queued) 場排隊）" : "") + "，現在開始錄新的一場也可以。" : nil
        let endHint = hint.isEmpty ? "也可以從選單列的「結束會議錄音」結束。" : "也可以再\(hint)結束。"
        switch phase {
        case .idle:
            let start = hint.isEmpty ? "也可以從選單列的「開始錄會議」開始。" : "也可以\(hint)，或從選單列開始。"
            return MeetingStartState(title: "開始錄會議", status: "", howTo: start, recording: false, picksKind: true, busy: false,
                                     processing: processingLine)
        case .starting:
            return MeetingStartState(title: "正在開始…", status: "會議錄音正在開始", howTo: endHint, recording: true, picksKind: false,
                                     busy: true, processing: processingLine)
        case .recording:
            let what = (kind ?? .meeting).title
            return MeetingStartState(title: "結束錄音", status: "已經錄了 \(MeetingController.clock(elapsed))・\(what)", howTo: endHint,
                                     recording: true, picksKind: false, busy: false, processing: processingLine)
        case .stopping:
            return MeetingStartState(title: "正在結束…", status: "會議錄音正在收尾，存好就會開始整理", howTo: "", recording: true,
                                     picksKind: false, busy: true, processing: processingLine)
        }
    }
}

/// 主視窗「會議」頁最上面：開始錄會議／結束錄音。跟快捷鍵、選單列走同一個開始與結束。
/// 不用滑鼠提示（.help）：說明都直接寫在畫面上。
struct MeetingStartBar: View {
    @ObservedObject var meeting: MeetingController
    let hint: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = MeetingColors(scheme)
        let state = MeetingStartState.make(phase: meeting.phase, elapsed: meeting.elapsed, kind: meeting.recordingKind,
                                           processing: meeting.processingFolder != nil || meeting.waitingForOtherProcessor,
                                           queued: meeting.queue.count, hint: hint, held: meeting.buttonHeld)
        // 被點的元件不能在同一個動作裡消失、被換掉或被插東西擠走：這裡每個元件都一直在，只換字、換透明度、停用；
        // 每一行高度固定，按下開始或結束時按鈕不跳。
        HStack(alignment: .top, spacing: 18) {
            Button { meeting.toggleFromButton(kind: meeting.nextKind) } label: {
                HStack(spacing: 8) {
                    ZStack {
                        ProgressView().controlSize(.small).tint(.white).opacity(state.busy ? 1 : 0)
                        Image(systemName: state.recording ? "stop.fill" : "record.circle").font(.system(size: 14, weight: .semibold))
                            .opacity(state.busy ? 0 : 1)
                    }.frame(width: 18, height: 18)
                    Text(state.title).font(.system(size: 15, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18).padding(.vertical, 11)
                .frame(minWidth: 156)
                .background(RoundedRectangle(cornerRadius: 10).fill(state.recording ? Color(red: 0.80, green: 0.22, blue: 0.20) : accent))
                .opacity(state.busy || state.held ? 0.75 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 10))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(state.recording ? "結束會議錄音，\(state.status)" : "開始錄會議，這場是\(meeting.nextKind.title)")
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 10) {
                    Text("這場是").font(.system(size: 12)).foregroundStyle(.secondary)
                    Picker("這場是", selection: $meeting.nextKind) {
                        ForEach(MeetingKind.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                        .disabled(!state.picksKind)
                        .opacity(state.picksKind ? 1 : 0.45)
                }
                // 同一行：沒在錄時是選項的說明，錄音中換成「已經錄了多久」
                HStack(spacing: 0) {
                    // 紅點一直在，沒在錄時收成 0 寬、透明（不加不減元件，說明文字也不會被往右推）
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                        .frame(width: meeting.phase == .recording ? 14 : 0, alignment: .leading)
                        .opacity(meeting.phase == .recording ? 1 : 0)
                    Text(state.picksKind ? meeting.nextKind.explain : state.status)
                        .font(.system(size: state.picksKind ? 12 : 13, weight: state.picksKind ? .regular : .medium))
                        .foregroundStyle(state.picksKind ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        .monospacedDigit().lineLimit(1)
                }
                .frame(height: 17)
                Text(state.howTo.isEmpty ? " " : state.howTo).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                Text(state.processing ?? " ").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    .opacity(state.processing == nil ? 0 : 1)
                    .accessibilityHidden(state.processing == nil)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.vertical, 14)
        .background(RoundedRectangle(cornerRadius: 12).fill(c.track.opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(c.line, lineWidth: 1))
    }
}
