import SwiftUI

struct SeedRecordingView: View {
    @ObservedObject var store: VoiceStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text(store.seedScript?.title ?? "錄下你的聲音").font(.system(size: 25, weight: .semibold))
                Spacer()
                Button("關閉") { dismiss() }.disabled(store.busy)
            }
            Text(store.seedScript?.instructions ?? "用平常的語氣說，每段停一秒。")
                .font(.system(size: 14)).lineSpacing(4).foregroundStyle(.secondary)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    ForEach(store.seedScript?.paragraphs ?? []) { paragraph in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(paragraph.tone).font(.system(size: 12, weight: .medium)).foregroundStyle(accent)
                            Text(paragraph.text).font(.system(size: 19)).lineSpacing(8).textSelection(.enabled)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
            }
            Divider()
            HStack(spacing: 14) {
                if store.recordingForSeed && store.stage == .recording {
                    MeterView(level: store.level).frame(width: 75, height: 26)
                    Text("\(Int(store.elapsed)) 秒").monospacedDigit()
                    Spacer()
                    Button("取消這次錄音") { store.cancel() }
                    Button("結束錄音並整理素材") { store.finishRecording() }.buttonStyle(.borderedProminent)
                } else if store.stage == .working {
                    ProgressView().controlSize(.small)
                    Text(store.status).font(.system(size: 12)).lineLimit(2)
                    Spacer()
                    Button("取消") { store.cancel() }
                } else {
                    Text(store.seedTranscript.isEmpty ? "這次錄音只存素材，不會貼到其他 App。" : store.voiceBankNote)
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Button(store.seedTranscript.isEmpty ? "開始錄製範例" : "再錄一段") {
                        store.toggleRecording(voiceSeed: true)
                    }.buttonStyle(.borderedProminent).disabled(store.busy)
                }
            }.frame(minHeight: 36)
        }.padding(28).frame(width: 740, height: 700).background(.white)
            .onDisappear { if store.recordingForSeed && store.busy { store.cancel() } }
    }
}
