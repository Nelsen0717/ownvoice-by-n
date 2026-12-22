import SwiftUI

struct ShortcutSettings: View {
    @ObservedObject var store: VoiceStore
    @State private var editing = false
    @State private var draft = DictationShortcut.standard
    @State private var useFunctionKey = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var current: DictationShortcut { store.effectiveShortcut }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("開始與結束口述").font(.system(size: 15, weight: .semibold))
                    Text(current.functionKey ? "點一下 fn 開始、再點一下結束；按住說完放開也會結束。" : "在任何 App 使用同一組按鍵，說完直接輸入。")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 12)
                HStack(spacing: 4) {
                    ForEach(current.keyCaps, id: \.self) { key in keycap(key) }
                }.accessibilityElement(children: .ignore).accessibilityLabel(current.label)
            }
            HStack {
                Label(store.shortcutReady ? "已就緒" : "尚未就緒，請換一組按鍵或重試", systemImage: store.shortcutReady ? "checkmark.circle" : "exclamationmark.circle")
                    .font(.caption).foregroundStyle(store.shortcutReady ? accent : .secondary)
                if store.shortcutReady && store.dictationShortcut.functionKey && !current.functionKey {
                    Text("· fn 需要輔助使用權限，暫時用組合鍵").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("更換快捷鍵") {
                    draft = store.dictationShortcut; useFunctionKey = draft.functionKey
                    store.shortcutError = nil; editing = true
                }.disabled(store.busy).accessibilityIdentifier("change-shortcut")
            }
        }.padding(20).background(accent.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
        .sheet(isPresented: $editing, onDismiss: { store.shortcutError = nil }) {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("換成你順手的按法").font(.system(size: 23, weight: .semibold))
                    Text("儲存後立即生效，在任何 App 都一樣。").font(.system(size: 13)).foregroundStyle(.secondary)
                }
                Picker("按法", selection: $useFunctionKey) {
                    Text("🌐 fn 單鍵").tag(true)
                    Text("組合鍵").tag(false)
                }.pickerStyle(.segmented).labelsHidden().frame(width: 260)
                    .onChange(of: useFunctionKey) { _, value in
                        draft = value ? .fn : (store.dictationShortcut.functionKey ? .combo : store.dictationShortcut)
                        store.shortcutError = nil
                    }
                if useFunctionKey {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("跟 Typeless 一樣：點一下開始，再點一下結束。按住說完、放開就結束。")
                            .font(.system(size: 13)).lineSpacing(3)
                        Text("fn 和 ⌥ 一起點一下是整理口述，和 ⇧ 一起點是翻譯口述，和空白鍵一起點是問答口述；不用按住，說完再點一下 fn。錄到一半才決定也來得及。原聲會接管 fn 鍵，系統的表情符號視窗不會跳出來；fn 搭配其他按鍵的功能照常。會議錄音不經過 fn：連按兩下右邊的 ⌘ 開始，再連按兩下結束。")
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineSpacing(3)
                    }.frame(minHeight: 80, alignment: .topLeading)
                } else {
                    HStack(spacing: 8) {
                        ForEach(DictationShortcut.modifierKeys, id: \.1) { symbol, flag in
                            Button {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.12)) { draft.modifiers ^= flag }
                                store.shortcutError = nil
                            } label: {
                                VStack(spacing: 5) {
                                    Text(symbol).font(.system(size: 22, weight: .medium))
                                    Text(modifierName(flag)).font(.system(size: 10))
                                }.frame(width: 74, height: 57)
                                    .foregroundStyle(draft.modifiers & flag != 0 ? .white : ink)
                                    .background(draft.modifiers & flag != 0 ? accent : Color.black.opacity(0.045), in: RoundedRectangle(cornerRadius: 9))
                            }.buttonStyle(.plain).accessibilityLabel(modifierName(flag))
                                .accessibilityValue(draft.modifiers & flag != 0 ? "已選取" : "未選取")
                        }
                        Picker("按鍵", selection: $draft.keyCode) {
                            ForEach(DictationShortcut.keys, id: \.1) { title, code in Text(title).tag(code) }
                        }.labelsHidden().frame(width: 105).accessibilityLabel("按鍵")
                            .onChange(of: draft.keyCode) { _, _ in store.shortcutError = nil }
                    }.frame(minHeight: 80, alignment: .topLeading)
                }
                Text(draft.label).font(.system(size: 19, weight: .medium)).frame(maxWidth: .infinity).padding(.vertical, 8)
                Text(store.shortcutError ?? draft.validationError ?? "儲存前會檢查能否註冊；如果被占用，會保留原來的快捷鍵。")
                    .font(.system(size: 12)).foregroundStyle(store.shortcutError != nil || draft.validationError != nil ? .red : .secondary)
                    .frame(minHeight: 38, alignment: .topLeading).accessibilityIdentifier("shortcut-result")
                Divider()
                HStack {
                    Button("恢復預設") { draft = .standard; useFunctionKey = draft.functionKey; store.shortcutError = nil }
                    Spacer()
                    Button("取消") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("儲存快捷鍵") { if store.updateShortcut(draft) { editing = false } }
                        .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                        .disabled(store.busy || draft.validationError != nil)
                }
            }.padding(28).frame(width: 510).tint(accent)
        }
    }
    private func keycap(_ key: String) -> some View {
        Text(key).font(.system(size: 15, weight: .medium)).padding(.horizontal, 10).padding(.vertical, 8)
            .background(.white, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(ink.opacity(0.12), lineWidth: 1))
    }
    private func modifierName(_ flag: UInt32) -> String {
        [UInt32(4096): "Control", UInt32(2048): "Option", UInt32(512): "Shift", UInt32(256): "Command"][flag] ?? ""
    }
}
