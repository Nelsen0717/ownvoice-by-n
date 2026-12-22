import AppKit
import SwiftUI

struct PreparedPaste {
    let id = UUID()
    let text: String
    let origin: String
}

/// The visible text, destination and button action travel as one value.
/// A later poll must not retarget an already rendered button's action.
struct PastePreview {
    let draft: PreparedPaste
    let target: PasteTarget
}

/// Clicking a delivery button must leave the destination's insertion point intact.
final class PastePalette: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(store: VoiceStore) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 390, height: 220),
                   styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "貼到其他 App · 原聲 by N"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = NSHostingView(rootView: PastePaletteView(store: store))
    }
}

private struct PastePaletteView: View {
    @ObservedObject var store: VoiceStore

    var body: some View {
        let preview = store.pastePreview
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                VoiceRibbon(active: false, level: 0.35).frame(width: 40, height: 34)
                VStack(alignment: .leading, spacing: 3) {
                    Text(preview.map { "貼到 \($0.target.appName)" } ?? "選好輸入位置")
                        .font(.system(size: 17, weight: .semibold))
                    Text("文字帶過去，焦點留在原處").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            Text(store.preparedPaste?.text ?? "")
                .font(.system(size: 13)).lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10).background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            Text(store.pasteHint).font(.system(size: 12)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("取消") { store.dismissPastePalette() }.disabled(store.busy)
                Spacer()
                if store.busy { ProgressView().controlSize(.small) }
                Button(preview.map { "貼到 \($0.target.appName)" } ?? "先選輸入欄位") {
                    if let preview { store.pasteFromPalette(preview) }
                }
                    .buttonStyle(.borderedProminent).disabled(store.busy || preview == nil)
            }
        }
        .padding(20).frame(width: 390, height: 220).background(.white).tint(accent)
        .preferredColorScheme(.light)
    }
}
