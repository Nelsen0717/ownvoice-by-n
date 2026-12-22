import AppKit

// 錄音條（開會時畫面上那一條「會議錄音中 00:00」）可以拖走、位置會記住。
// 2026-12-19：它固定在螢幕上緣正中，會壓在瀏覽器分頁、視窗標題上；滑鼠停一下它就接走點擊，擋到底下的東西又移不開。
// 這個檔只管「放哪、怎麼拖、記在哪」；滑鼠停一下才點得到、面板開關在 MeetingLivePanel.swift。

/// 錄音條按下去之後是「點一下」還是「拖走」：滑鼠移動超過 4 點才算拖，手稍微滑一下的點擊不會變成搬位置。
struct IndicatorDrag: Equatable {
    static let slop: CGFloat = 4
    let startMouse: NSPoint
    let startOrigin: NSPoint
    private(set) var moved = false

    init(startMouse: NSPoint, startOrigin: NSPoint) {
        self.startMouse = startMouse
        self.startOrigin = startOrigin
    }

    /// 滑鼠現在在 mouse（螢幕座標）：回傳錄音條左下角該放哪；還沒超過門檻回 nil（還算點一下）。
    mutating func origin(mouse: NSPoint) -> NSPoint? {
        let dx = mouse.x - startMouse.x, dy = mouse.y - startMouse.y
        if !moved && hypot(dx, dy) < Self.slop { return nil }
        moved = true
        return NSPoint(x: startOrigin.x + dx, y: startOrigin.y + dy)
    }
}

/// 錄音條放哪：預設在螢幕上緣正中；拖過就記在偏好設定，下一場（重開原聲也一樣）從那裡出現。
/// 拖回預設位置附近會吸回去，並忘掉記的位置。
enum MeetingIndicatorPlacement {
    static let key = "meetingIndicatorOrigin"
    static let topInset: CGFloat = 8
    /// 放開時離預設位置這麼近就吸回預設。
    static let snap: CGFloat = 18

    static func defaultOrigin(size: NSSize, visible: NSRect) -> NSPoint {
        NSPoint(x: (visible.midX - size.width / 2).rounded(), y: visible.maxY - size.height - topInset)
    }

    /// 整條留在螢幕可用範圍裡（不會被拖到選單列底下、Dock 底下或螢幕外）。
    static func clamp(_ origin: NSPoint, size: NSSize, visible: NSRect) -> NSPoint {
        NSPoint(x: max(visible.minX, min(origin.x, visible.maxX - size.width)).rounded(),
                y: max(visible.minY, min(origin.y, visible.maxY - size.height)).rounded())
    }

    static func isDefault(_ origin: NSPoint, size: NSSize, visible: NSRect) -> Bool {
        let d = defaultOrigin(size: size, visible: visible)
        return hypot(origin.x - d.x, origin.y - d.y) <= snap
    }

    /// 要顯示時放哪：記的位置還落在某個螢幕上就用它（夾回那個螢幕裡），不然回主螢幕的預設位置。
    /// screens 是每個螢幕的可用範圍。
    static func restore(saved: NSPoint?, size: NSSize, screens: [NSRect], main: NSRect) -> NSPoint {
        if let saved {
            let center = NSPoint(x: saved.x + size.width / 2, y: saved.y + size.height / 2)
            if let visible = screens.first(where: { $0.contains(center) }) {
                return clamp(saved, size: size, visible: visible)
            }
        }
        return defaultOrigin(size: size, visible: main)
    }

    static func encode(_ origin: NSPoint) -> String { "\(Int(origin.x.rounded())),\(Int(origin.y.rounded()))" }

    static func decode(_ text: String?) -> NSPoint? {
        guard let parts = text?.split(separator: ","), parts.count == 2,
              let x = Int(parts[0]), let y = Int(parts[1]), abs(x) < 100_000, abs(y) < 100_000 else { return nil }
        return NSPoint(x: x, y: y)
    }

    static func load(_ defaults: UserDefaults) -> NSPoint? { decode(defaults.string(forKey: key)) }

    /// origin 是 nil＝回到預設，把記的位置清掉。
    static func save(_ origin: NSPoint?, _ defaults: UserDefaults) {
        if let origin { defaults.set(encode(origin), forKey: key) } else { defaults.removeObject(forKey: key) }
    }
}

/// 錄音條的視窗。滑鼠事件在這裡自己分：按下去沒移動是「點一下」（開關會議面板），按住移動是搬位置。
/// 不交給 SwiftUI 的手勢：拖的時候視窗跟著滑鼠走，手勢拿到的座標也跟著視窗跑，分不出來。
/// 平常整個視窗點得穿過去（ignoresMouseEvents），滑鼠停一下才收得到這些事件。
/// 其餘跟口述浮窗的視窗（VoiceHUDPanel）一樣：不搶焦點、不畫系統陰影（膠囊的淡陰影由 SwiftUI 貼著形狀畫）。
final class MeetingIndicatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override init(contentRect: NSRect, styleMask style: NSWindow.StyleMask, backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: style, backing: backing, defer: flag)
        super.hasShadow = false
    }
    override var hasShadow: Bool {
        get { super.hasShadow }
        set { super.hasShadow = false }
    }

    var onClick: () -> Void = {}
    var onDragBegan: () -> Void = {}
    /// 拖到哪（還沒夾進螢幕的位置）；由外面決定實際放哪。
    var onDragMoved: (NSPoint) -> Void = { _ in }
    var onDragEnded: () -> Void = {}
    /// 滑鼠在螢幕上的位置；測試可換。
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private(set) var drag: IndicatorDrag?

    /// 沒收到「放開」拖動就結束了：之後才到的拖、放開都不算數。
    func cancelDrag() { drag = nil }

    /// 按在膠囊形狀裡才算（視窗四個角是透明的）。
    static func hits(_ point: NSPoint, size: NSSize) -> Bool {
        let r = size.height / 2
        guard point.x >= 0, point.x <= size.width, point.y >= 0, point.y <= size.height else { return false }
        if point.x < r { return hypot(point.x - r, point.y - r) <= r }
        if point.x > size.width - r { return hypot(point.x - (size.width - r), point.y - r) <= r }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            guard Self.hits(event.locationInWindow, size: frame.size) else { return }
            drag = IndicatorDrag(startMouse: mouseLocation(), startOrigin: frame.origin)
        case .leftMouseDragged:
            guard var current = drag else { return }
            let wasMoved = current.moved
            let origin = current.origin(mouse: mouseLocation())
            drag = current
            guard let origin else { return }
            if !wasMoved { onDragBegan() }
            onDragMoved(origin)
        case .leftMouseUp:
            guard let current = drag else { return }
            drag = nil
            if current.moved { onDragEnded() } else { onClick() }
        default:
            super.sendEvent(event)
        }
    }
}
