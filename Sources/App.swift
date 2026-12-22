import SwiftUI
import AppKit

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Resolve the running Dock tile from this bundle after a local update.
        if let icon = BrandAssets.icon { NSApp.applicationIconImage = icon }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        VoiceStore.shared.flushOutputEdits()
        if VoiceStore.shared.hasUnsavedHistory {
            VoiceStore.shared.showMain()
            VoiceStore.shared.error = "還有尚未存好的紀錄。請先按「重試儲存」，完成後再結束原聲。"
            return .terminateCancel
        }
        // 會議錄音中：先把錄音好好收尾（寫好檔頭、拿掉鎖檔）再結束，整理留到下次開原聲。
        guard VoiceStore.shared.meeting.isActive else { return .terminateNow }
        Task { @MainActor in
            await VoiceStore.shared.meeting.stopForQuit()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) { VoiceStore.shared.shutdown() }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        VoiceStore.shared.showMain(); return true
    }
}

@main
struct OwnVoiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = VoiceStore.shared
    var body: some Scene {
        Window("原聲 by N", id: "main") { MainView(store: store) }
            .defaultSize(width: 1020, height: 790)
            .windowStyle(.hiddenTitleBar)
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("設定…") { store.showSettings() }.keyboardShortcut(",", modifiers: .command)
                }
            }
        MenuBarExtra {
            Button(store.stage == .recording ? "結束錄音" : "開始口述　\(store.effectiveShortcut.label)") { store.toggleRecording(fromShortcut: true) }.disabled(store.stage == .working)
            if store.stage != .recording {
                Button("翻譯口述　\(store.effectiveShortcut.translateLabel)") { store.toggleRecording(fromShortcut: true, mode: .translate) }.disabled(store.busy)
                Button("問答口述　\(store.effectiveShortcut.askLabel)") { store.toggleRecording(fromShortcut: true, mode: .ask) }.disabled(store.busy)
                Button("整理口述　\(store.effectiveShortcut.rewriteLabel)") { store.toggleRecording(fromShortcut: true, mode: .rewrite) }.disabled(store.busy)
            }
            MeetingMenuItems(meeting: store.meeting, shortcutLabel: store.effectiveShortcut.meetingLabel) {
                store.meetingLibrary.showList(); store.section = "會議"; store.showMain()
            }
            Button("再貼一次最近的文字　⌃⌘V") { store.pasteLatest() }.disabled(store.busy || store.latestText.isEmpty)
            if store.watchingEdits { Text("正在留意這段文字的用詞修改") }
            Button("原聲記住的你") { store.section = "我的語氣"; store.showMain() }
            Button("開啟原聲") { store.showMain() }
            Button("設定…") { store.showSettings() }
            Divider()
            Text("原聲 by N · 全程本機處理")
            Button("結束原聲") { NSApp.terminate(nil) }
        } label: {
            MenuBarLabel(store: store, meeting: store.meeting)
        }
    }
}

/// 選單列圖示；會議錄音中旁邊多一行已錄時間，整理中顯示「整理中」。
private struct MenuBarLabel: View {
    @ObservedObject var store: VoiceStore
    @ObservedObject var meeting: MeetingController
    var body: some View {
        HStack(spacing: 4) {
            if let mark = BrandAssets.mark {
                Image(nsImage: mark)
            } else {
                Image(systemName: "waveform")
            }
            if let text = meeting.menuBarText { Text(text).monospacedDigit() }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(store.stage == .recording ? "原聲 by N，正在錄音" :
            (meeting.isRecording ? "原聲 by N，會議錄音中" : "原聲 by N"))
    }
}

/// 選單列裡會議錄音的幾項：開始／結束、錄音中與整理中的狀態、貼上最近一場、在 Finder 顯示。
private struct MeetingMenuItems: View {
    @ObservedObject var meeting: MeetingController
    let shortcutLabel: String
    let openList: () -> Void
    var body: some View {
        Divider()
        // 跟主視窗會議頁那顆按鈕同一套說法；快捷鍵開始的一律是「會議」
        Button(MeetingController.menuTitle(meeting.phase, shortcut: shortcutLabel)) { meeting.toggle() }
            .disabled(meeting.phase == .starting || meeting.phase == .stopping)
        if meeting.isRecording {
            Text("會議錄音中　" + MeetingController.clock(meeting.elapsed))
            // 備用入口：錄音條被別的東西蓋住、或不方便停在上面時
            Button("顯示會議面板") { meeting.live.open() }.disabled(meeting.phase != .recording)
        }
        if meeting.resumeOffer != nil && meeting.phase == .idle {
            // 面板被別的視窗蓋住時，選單列也找得到
            Button("接著錄上一場中斷的會議（\(meeting.resumeOfferLength)）") { meeting.acceptResume() }
            Button("上一場中斷的會議不接了，直接整理") { meeting.declineResume() }
        }
        if meeting.processingFolder != nil {
            Text(meeting.queue.isEmpty ? "會議記錄整理中…" : "會議記錄整理中…（還有 \(meeting.queue.count) 場排隊）")
        }
        if meeting.waitingForOtherProcessor && meeting.processingFolder == nil {
            Text("會議記錄整理中…（等上一個整理行程結束）")
        }
        Button("貼上最近一場會議記錄…") { meeting.showLatestReady() }.disabled(meeting.latestReady == nil)
        if meeting.latestFailed {
            Button("重新整理最近一場會議") { meeting.reprocessLatest() }
        }
        Button("在 Finder 顯示最近一場會議") { meeting.revealLatest() }.disabled(meeting.latestFolder == nil)
        Button("會議記錄…") { openList() }
        Divider()
    }
}
