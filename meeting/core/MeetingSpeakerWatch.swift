import AppKit
import ApplicationServices

// 會議錄音中，記下線上會議 App（Teams、瀏覽器裡的 Google Meet、Zoom）畫面上「現在誰在講話、有哪些與會者」。
// 只讀輔助使用（AX）介面、不點任何東西；這一輪只記錄，不拿來掛名字。
//
// 解析規則改寫自 Yogurt（FrigadeHQ/yogurt，MIT 授權，Copyright 2026 Frigade）的
// app/src/main/callNames/parse.ts 與 app/native/yogurt-mac/main.swift（讀取提交 f6b9571，2026-11-21）。
// 移植的是判斷邏輯，不是整個檔案；中文介面的字樣是我們自己補的猜測，還沒有真實會議驗過。
//
// 輸出（都在該場會議資料夾）：
// - speaker-timeline.jsonl：有變化才寫一列 {"host_ns","t","app","speaking":[名字]} 或 {"participants":[…],"me":…}。
//   host_ns 跟錄音的 *.timeline.jsonl 同一個時鐘，會後可以換成整場的秒數。名字是與會者個資，只寫在這個檔。
// - speaker-watch.json：結構診斷。從畫面讀來的字一律不原樣寫出：只留元素角色（AX 開頭的系統常數）、層級、數量、
//   跟我們自己字表完全相同的介面字（例如「active speaker」）、狀態類別（「[狀態]」）與字數（「‹8›」）；
//   DOM class 與識別碼除了我們認得的幾個之外，只留「這次執行內才對得起來」的雜湊與字數（雜湊種子每次啟動隨機、不寫檔）。

// MARK: - 解析（純函式，可用假資料測）

/// 會議 App 視窗裡的一個介面元素：只抄解析要用的欄位；打字欄位的內容一律不抄。
struct CallNode {
    var role: String
    var subrole: String? = nil
    var desc: String? = nil
    var title: String? = nil
    var value: String? = nil
    var ident: String? = nil
    var classes: [String] = []
    var kids: [CallNode] = []
    var texts: [String] { [desc, title, value].compactMap { $0 } }
}

struct CallWindow { var title: String?; var tree: CallNode }

enum CallApp: String, CaseIterable { case teams, zoom, meet }

struct CallReading: Equatable {
    var speaking: [String] = []
    var participants: [String] = []
    var me: String? = nil
}

enum CallReader {
    static func read(_ app: CallApp, _ windows: [CallWindow]) -> CallReading {
        switch app {
        case .zoom: return readZoom(windows)
        case .meet: return readMeet(windows)
        case .teams: return readTeams(windows)
        }
    }

    static func walk(_ n: CallNode, _ up: [CallNode] = [], _ fn: (CallNode, [CallNode]) -> Void) {
        fn(n, up)
        guard !n.kids.isEmpty else { return }
        let next = up + [n]
        for k in n.kids { walk(k, next, fn) }
    }

    static func low(_ s: String) -> String { s.precomposedStringWithCompatibilityMapping.lowercased().trimmingCharacters(in: .whitespaces) }

    static func uniq(_ xs: [String]) -> [String] {
        var seen = Set<String>(), out = [String]()
        for x in xs where seen.insert(low(x)).inserted { out.append(x) }
        return out
    }

    static func match(_ pattern: String, _ text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "" }
    }

    static func test(_ pattern: String, _ text: String) -> Bool { match(pattern, text) != nil }

    static let staticText: Set<String> = ["AXStaticText", "AXHeading"]
    static let rows: Set<String> = ["AXRow", "AXCell"]
    static let outlines: Set<String> = ["AXOutline", "AXTable", "AXList"]

    // MARK: Zoom（桌面 App us.zoom.xos）
    // 每個視訊格是 AXTabGroup，說明是「名字, Computer audio unmuted, Video off」，講話的那格最後多「, Active speaker」
    // （三人以上才會標）。與會者面板是名為「Participants list」的清單，自己那列是「名字 (me)」。
    // 中文字樣：簡體取自 Yogurt；繁體是猜的，還沒驗。
    static let zoomAudio: Set<String> = ["computer audio unmuted", "computer audio muted", "电脑音频开启", "电脑音频静音", "電腦音訊已開啟", "電腦音訊已靜音", "電腦音訊未靜音"]
    static let zoomActive: Set<String> = ["active speaker", "当前演讲者", "目前發言者", "作用中的發言者", "正在發言"]
    static let zoomTalking = ["Talking:", "正在发言：", "正在說話：", "發言中："]
    static let zoomLists: Set<String> = ["participants list", "参会者列表", "參與者清單", "參與者列表"]
    static let zoomOther = #"^(video (on|off)|no audio|telephone.*|screen sharing.*|pinned|spotlighted|視訊已(開啟|關閉)|视频已(开启|关闭))$"#
    static let zoomTags = #"\s*[(（]\s*(?:me|host|co-host|guest|我|主持人|聯合主持人|来宾|來賓)(?:\s*[,，、]\s*(?:me|host|co-host|guest|我|主持人|聯合主持人|来宾|來賓))*\s*[)）]\s*$"#

    static func cleanZoom(_ raw: String) -> String? {
        var name = raw.precomposedStringWithCompatibilityMapping.trimmingCharacters(in: .whitespaces)
        while let m = match(zoomTags, name), let r = name.range(of: m[0], options: .backwards) { name.removeSubrange(r) }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty || test(#"^participants \("#, name) ? nil : name
    }

    static func zoomTile(_ description: String) -> (name: String, talking: Bool)? {
        var fields = description.precomposedStringWithCompatibilityMapping.components(separatedBy: CharacterSet(charactersIn: ",、，")).map { $0.trimmingCharacters(in: .whitespaces) }
        var talking = false, known = false
        while fields.count > 1 {
            let f = low(fields.last!)
            if zoomActive.contains(f) { talking = true; known = true }
            else if zoomAudio.contains(f) { known = true }
            else if !test(zoomOther, f) { break }
            fields.removeLast()
        }
        guard known, let name = cleanZoom(fields.joined(separator: ", ")) else { return nil }
        return (name, talking)
    }

    static func readZoom(_ windows: [CallWindow]) -> CallReading {
        var out = CallReading()
        for w in windows {
            walk(w.tree) { n, up in
                if n.role == "AXTabGroup", let words = n.desc ?? n.title, let tile = zoomTile(words) {
                    out.participants.append(tile.name)
                    if tile.talking { out.speaking.append(tile.name) }
                }
                if staticText.contains(n.role) {
                    for raw in [n.value, n.title].compactMap({ $0 }) {
                        let v = raw.precomposedStringWithCompatibilityMapping
                        for key in zoomTalking where v.hasPrefix(key) {
                            if let name = cleanZoom(String(v.dropFirst(key.count))) { out.speaking.append(name) }
                        }
                    }
                }
                if rows.contains(n.role), up.contains(where: { outlines.contains($0.role) && zoomLists.contains(low($0.desc ?? $0.title ?? "")) }) {
                    var text: String?
                    walk(n) { x, _ in if text == nil, staticText.contains(x.role) { text = x.value ?? x.title } }
                    guard let text, let name = cleanZoom(text) else { return }
                    out.participants.append(name)
                    if test(#"[(（]\s*(?:[^)）]*[,，、]\s*)?(?:me|我)\s*[)）]\s*$"#, text) { out.me = name }
                }
            }
        }
        out.speaking = uniq(out.speaking); out.participants = uniq(out.participants)
        return out
    }

    // MARK: Google Meet（瀏覽器）
    // Meet 不用文字標「誰在講話」：講話的那格多一個 CSS class（Yogurt 2026-10 量到的是 v5h6Xc，Google 改版就會變）。
    // 每格是名字文字往上第 7 層的元素，且那一格裡只有這一個名字。
    static let meetTalkingClasses: Set<String> = ["v5h6Xc"]
    static let meetTileUp = 7
    static let meetWords: Set<String> = ["meet", "reframe", "captions", "chat", "people", "activities", "host controls", "present", "raise hand", "reactions",
                                         "recaptcha", "upgrade", "字幕", "聊天", "使用者", "參與者", "活動", "主持人控制項", "立即分享", "舉手", "表情回應"]
    static let meetSelf: Set<String> = ["you", "你", "您"]
    static let liveRoles: Set<String> = ["AXApplicationAlert", "AXApplicationStatus", "AXApplicationLog", "AXApplicationTimer", "AXApplicationMarquee"]
    static let meetPage: Set<String> = ["AXWindow", "AXWebArea"]

    static func meetName(_ text: String) -> String? {
        var name = text.precomposedStringWithCompatibilityMapping
        if let m = match(#"\s*[(（](presenting|presentation|you|簡報|正在簡報|你)[^)）]*[)）]\s*$"#, name), let r = name.range(of: m[0], options: .backwards) { name.removeSubrange(r) }
        name = name.trimmingCharacters(in: .whitespaces)
        guard name.count >= 2 || (name.count == 1 && meetSelf.contains(low(name))), name.count <= 60,
              name.rangeOfCharacter(from: .letters) != nil else { return nil }
        if test(#"^\d{1,2}[:.]\d{2}(\s?[AP]M)?$|^[a-z]{3}-[a-z]{4}-[a-z]{3}$|says in chat|^(AM|PM|上午|下午)$|^\d+$"#, name) { return nil }
        if test(#"\d|[?!…:/⌘？！：]|\.\.|\s[-–—|]\s|[。，]"#, name) || meetWords.contains(low(name)) { return nil }
        let words = name.split(separator: " ").map(String.init)
        if name.hasSuffix("."), (words.last?.dropLast().count ?? 0) > 2 { return nil }
        if words.count > 5 { return nil }
        let particles: Set<String> = ["de", "del", "della", "der", "den", "di", "da", "das", "do", "dos", "du", "la", "le", "van", "von", "ter", "ten", "y", "e", "bin", "al", "el"]
        if words.count > 1, words.contains(where: { w in w.first.map { $0.isLowercase } == true && !particles.contains(w) }) { return nil }
        return name
    }

    static func readMeet(_ windows: [CallWindow], talkingClasses: Set<String> = meetTalkingClasses) -> CallReading {
        var groups: [(path: [Int], names: [String], root: CallNode)] = []
        for w in windows {
            if let t = w.title, !test(#"\bMeet\b"#, t) { continue }
            let skip = Set((w.title ?? "").components(separatedBy: " - ").map(low))
            // 用「從根走到這個元素的位置」當格子的身分（Swift 的結構沒有參考相等）
            func visit(_ n: CallNode, _ up: [CallNode], _ path: [Int]) {
                if staticText.contains(n.role), up.count >= meetTileUp,
                   !up.contains(where: { liveRoles.contains($0.subrole ?? "") || liveRoles.contains($0.role) }),
                   !up.contains(where: { !meetPage.contains($0.role) && test(#"\b(chat|messages?)\b|聊天|訊息"#, $0.desc ?? $0.title ?? "") }),
                   let text = n.value ?? n.title, let name = meetName(text), !skip.contains(low(name)) {
                    let rootPath = Array(path.prefix(path.count - meetTileUp))
                    let root = up[up.count - meetTileUp]
                    if let i = groups.firstIndex(where: { $0.path == rootPath }) { groups[i].names.append(name) }
                    else { groups.append((rootPath, [name], root)) }
                }
                let next = up + [n]
                for (i, k) in n.kids.enumerated() { visit(k, next, path + [i]) }
            }
            visit(w.tree, [], [])
        }
        var out = CallReading()
        for g in groups {
            let one = uniq(g.names)
            guard one.count == 1 else { continue }
            out.participants.append(one[0])
            if meetSelf.contains(low(one[0])) { out.me = one[0] }
            var talking = false
            walk(g.root) { x, _ in if x.classes.contains(where: talkingClasses.contains) { talking = true } }
            if talking { out.speaking.append(one[0]) }
        }
        out.speaking = uniq(out.speaking); out.participants = uniq(out.participants)
        return out
    }

    // MARK: Microsoft Teams（新版 com.microsoft.teams2 與舊版）
    // Teams 講話的人只有外框亮起，畫面樹裡沒有字也沒有 class；讀得到的是：與會者面板（名為 Participants／Attendees／People
    // 的清單）每列「名字, 角色, Muted|Unmuted」，以及部分版本的「名字, speaking」「Active speaker: 名字」。中文字樣是猜的。
    static let teamsSpeaking = [#"^(.{2,60}?)(?:,\s*|\s+is\s+)(?:speaking|talking)\b"#, #"\b(?:active speaker|now speaking|speaking now)[:,]?\s+(.{2,60})$"#,
                                #"^(.{2,60}?)\s*[，,]?\s*(?:正在說話|正在發言|發言中|說話中)"#, #"(?:目前發言者|作用中的發言者|正在說話)[:：]\s*(.{2,60})$"#]
    static let teamsStatus = #"^(?:muted|unmuted|mic(?:rophone)? (?:on|off)|video (?:is )?(?:on|off)|camera (?:is )?(?:on|off)|已靜音|未靜音|已取消靜音|麥克風已(?:開啟|關閉)|視訊已(?:開啟|關閉)|相機已(?:開啟|關閉))$"#
    static let teamsRole = #"^(?:organizer|presenter|guest|external|co-?organizer|attendee|host|co-?host|interpreter|召集人|共同召集人|簡報者|來賓|外部|出席者|主持人)$"#
    static let teamsSays = #"^(?:speaking|talking|active speaker|now speaking|正在說話|正在發言|發言中)$"#
    static let teamsMe = #"^(.{2,60}?)\s*[(（](?:you|me|你|我)[)）]"#
    static let teamsRowRoles: Set<String> = ["AXRow", "AXCell", "AXOutlineRow"]
    static let teamsLists: Set<String> = ["AXOutline", "AXTable", "AXList", "AXGroup"]
    static let teamsListName = #"^(?:meeting )?(?:participants|attendees|people|in (?:this|the) meeting)\b|^(?:參與者|與會者|出席者|此會議中|會議中)"#

    static func cleanTeams(_ s: String) -> String {
        var t = s
        if let re = try? NSRegularExpression(pattern: #"\s*[(（](?:organizer|presenter|guest|external|you|me|召集人|簡報者|來賓|外部|你|我)[)）]"#, options: [.caseInsensitive]) {
            t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: "")
        }
        return t.trimmingCharacters(in: CharacterSet(charactersIn: ",.:;，。：； ").union(.whitespaces))
    }

    static func teamsPersona(_ label: String) -> (name: String, speaking: Bool)? {
        let fields = label.precomposedStringWithCompatibilityMapping.components(separatedBy: CharacterSet(charactersIn: ",，")).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let state = fields.firstIndex(where: { test(teamsStatus, $0) }), state >= 1 else { return nil }
        var before = Array(fields[..<state])
        while before.count > 1, test(teamsRole, before.last!) { before.removeLast() }
        let name = cleanTeams(before.joined(separator: ", "))
        guard name.count >= 2, name.count <= 60 else { return nil }
        return (name, fields.contains { test(teamsSays, $0) })
    }

    static func inTeamsRoster(_ n: CallNode, _ up: [CallNode]) -> Bool {
        guard teamsRowRoles.contains(n.role) || up.contains(where: { teamsRowRoles.contains($0.role) }) else { return false }
        return up.contains { teamsLists.contains($0.role) && test(teamsListName, ($0.desc ?? $0.title ?? "").trimmingCharacters(in: .whitespaces)) }
    }

    static func readTeams(_ windows: [CallWindow]) -> CallReading {
        var out = CallReading()
        for w in windows {
            walk(w.tree) { n, up in
                let roster = inTeamsRoster(n, up)
                for label in n.texts {
                    for p in teamsSpeaking {
                        if let m = match(p, label) {
                            let name = cleanTeams(m[1])
                            if name.count >= 2, !test(#"^(you|me|你|我)\b"#, name) { out.speaking.append(name) }
                        }
                    }
                    if roster, let persona = teamsPersona(label) {
                        out.participants.append(persona.name)
                        if persona.speaking { out.speaking.append(persona.name) }
                    }
                    if roster, let m = match(teamsMe, label) {
                        let me = cleanTeams(m[1]); out.me = me; out.participants.append(me)
                    }
                }
            }
        }
        out.speaking = uniq(out.speaking); out.participants = uniq(out.participants.filter { $0.count >= 2 })
        return out
    }

    // MARK: 結構診斷（不含名字與內容）

    /// 會議 App 自己的介面字（按鈕、狀態、清單名）：畫面上的字跟這張表「完全相同」才寫，寫的是表裡的字。
    static let appWords: Set<String> = {
        var s: Set<String> = ["zoom meeting", "zoom webinar", "meeting", "meet", "microsoft teams", "you", "leave", "leave call", "hang up", "end call",
                              "mute mic", "unmute mic", "mute", "unmute", "participants", "attendees", "people", "chat", "speaking", "talking",
                              "organizer", "presenter", "guest", "external", "muted", "unmuted", "video on", "video off", "camera on", "camera off",
                              "離開", "掛斷", "結束通話", "靜音", "取消靜音", "已靜音", "未靜音", "參與者", "與會者", "出席者", "聊天", "正在說話",
                              "召集人", "簡報者", "來賓", "外部", "你", "我", "會議"]
        for x in zoomAudio.union(zoomActive).union(zoomLists) { s.insert(x) }
        return s
    }()

    /// DOM class 與識別碼裡我們認得、而且不可能是名字的幾個（講話中的 class、掛斷按鈕）。
    static let knownTokens: Set<String> = meetTalkingClasses.union(["hangup-button"])

    static func redact(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return "" }
        guard let re = try? NSRegularExpression(pattern: #"\s*[,，、]\s*|\s+[-–—|]\s+"#) else { return "‹\(flat.count)›" }
        var parts = [String](), last = flat.startIndex
        for m in re.matches(in: flat, range: NSRange(flat.startIndex..., in: flat)) {
            guard let r = Range(m.range, in: flat) else { continue }
            parts.append(piece(String(flat[last..<r.lowerBound])))
            last = r.upperBound
        }
        parts.append(piece(String(flat[last...])))
        return String(parts.joined(separator: ", ").prefix(160))
    }

    /// 一段字只會變成：字表裡的字、狀態類別、或字數。畫面上的原字一律不寫。
    private static func piece(_ p: String) -> String {
        if p.isEmpty { return p }
        let l = low(p)
        if let word = appWords.first(where: { $0 == l }) { return word }
        if test(teamsStatus, l) { return "[狀態]" }
        if test(teamsRole, l) { return "[角色]" }
        if test(teamsSays, l) { return "[講話中]" }
        if test(zoomOther, l) { return "[其他狀態‹\(p.count)›]" }
        return "‹\(p.count)›"
    }

    /// DOM class、識別碼：認得的照寫，其他換成雜湊與字數。Swift 的 Hasher 每次啟動用隨機種子，
    /// 所以同一份診斷裡同一個 class 對得起來（看得出哪個 class 跟著講話變），但無法從雜湊查回原字。
    static func safeToken(_ s: String) -> String {
        if knownTokens.contains(s) { return s }
        var h = Hasher()
        h.combine(s)
        return String(format: "#%06x", UInt32(truncatingIfNeeded: h.finalize()) & 0xFFFFFF) + "‹\(s.count)›"
    }

    /// 系統已知的元素角色與子角色（macOS AXRoleConstants／AXAttributeConstants 與 WebKit、Chromium 用到的）。
    /// 只有完全相同的才照寫；其他一律換成「[其他角色‹字數›]」，名字就算被拼進角色字串也不會留下。
    static let knownRoles: Set<String> = [
        // 角色
        "AXApplication", "AXSystemWide", "AXWindow", "AXSheet", "AXDrawer", "AXGrowArea", "AXImage", "AXUnknown", "AXButton", "AXRadioButton",
        "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXTabGroup", "AXTable", "AXColumn", "AXRow", "AXOutline", "AXBrowser", "AXScrollArea",
        "AXScrollBar", "AXRadioGroup", "AXList", "AXGroup", "AXValueIndicator", "AXComboBox", "AXSlider", "AXIncrementor", "AXBusyIndicator",
        "AXProgressIndicator", "AXRelevanceIndicator", "AXToolbar", "AXDisclosureTriangle", "AXTextField", "AXTextArea", "AXStaticText",
        "AXHeading", "AXMenuBar", "AXMenuBarItem", "AXMenu", "AXMenuItem", "AXSplitGroup", "AXSplitter", "AXColorWell", "AXTimeField",
        "AXDateField", "AXHelpTag", "AXMatte", "AXDockItem", "AXRuler", "AXRulerMarker", "AXGrid", "AXLevelIndicator", "AXCell",
        "AXLayoutArea", "AXLayoutItem", "AXHandle", "AXPopover", "AXLink", "AXWebArea", "AXListMarker", "AXMathRoot", "AXMathFraction",
        "AXDocument", "AXPage", "AXSegmentedControl", "AXOutlineRow", "AXGenericElement",
        // 子角色
        "AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXToolbarButton", "AXFullScreenButton", "AXSecureTextField", "AXTableRow",
        "AXStandardWindow", "AXDialog", "AXSystemDialog", "AXFloatingWindow", "AXSystemFloatingWindow",
        "AXDecorative", "AXIncrementArrow", "AXDecrementArrow", "AXIncrementPage", "AXDecrementPage", "AXSortButton", "AXSearchField",
        "AXTimeline", "AXRatingIndicator", "AXContentList", "AXDefinitionList", "AXDescriptionList", "AXToggle", "AXSwitch",
        "AXApplicationDockItem", "AXDocumentDockItem", "AXFolderDockItem", "AXMinimizedWindowDockItem", "AXURLDockItem",
        "AXDockExtraDockItem", "AXTrashDockItem", "AXSeparatorDockItem", "AXProcessSwitcherList", "AXTabButton", "AXTextAttachment",
        "AXTextLink", "AXApplicationAlert", "AXApplicationAlertDialog", "AXApplicationDialog", "AXApplicationGroup", "AXApplicationLog",
        "AXApplicationMarquee", "AXApplicationStatus", "AXApplicationTimer", "AXDocumentArticle", "AXDocumentMath", "AXDocumentNote",
        "AXLandmarkBanner", "AXLandmarkComplementary", "AXLandmarkContentInfo", "AXLandmarkMain", "AXLandmarkNavigation",
        "AXLandmarkRegion", "AXLandmarkSearch", "AXLandmarkForm", "AXUserInterfaceTooltip", "AXTabPanel", "AXWebApplication",
        "AXEmptyGroup", "AXFieldset", "AXSummary", "AXDetails", "AXMeter", "AXTerm", "AXDescription", "AXFooter", "AXSuggestion",
        "AXCodeStyleGroup", "AXDeleteStyleGroup", "AXInsertStyleGroup", "AXSubscriptStyleGroup", "AXSuperscriptStyleGroup",
        "AXRubyInline", "AXRubyText", "AXFigure", "AXSectionFooter", "AXSectionHeader", "AXMathMultiscript"
    ]

    static func roleToken(_ s: String) -> String { knownRoles.contains(s) ? s : "[其他角色‹\(s.count)›]" }

    static func structure(_ windows: [CallWindow], maxLines: Int = 80) -> [String: Any] {
        var roles = [String: Int](), depths = [Int](), classes = [String: Int](), lines = [String](), elements = 0
        for w in windows {
            lines.append("window \"\(redact(w.title ?? ""))\"")
            walk(w.tree) { n, up in
                elements += 1
                roles[roleToken(n.role) + (n.subrole.map { "/" + roleToken($0) } ?? ""), default: 0] += 1
                while depths.count <= up.count { depths.append(0) }
                depths[up.count] += 1
                for c in n.classes { classes[safeToken(c), default: 0] += 1 }
                let said = n.texts.map(redact)
                if (!said.isEmpty || n.ident != nil), lines.count < maxLines {
                    var line = String(repeating: "  ", count: min(up.count, 12)) + roleToken(n.role)
                    if let s = n.subrole { line += "/" + roleToken(s) }
                    if let i = n.ident { line += "#" + safeToken(i) }
                    if !said.isEmpty { line += " " + said.map { "\"\($0)\"" }.joined(separator: " ") }
                    if !n.classes.isEmpty { line += " ." + n.classes.prefix(6).map(safeToken).joined(separator: ".") }
                    lines.append(line)
                }
            }
        }
        let topClasses = classes.sorted { $0.value > $1.value }.prefix(40).map { ["class": $0.key, "count": $0.value] as [String: Any] }
        return ["windows": windows.count, "elements": elements, "max_depth": max(0, depths.count - 1), "roles": roles,
                "per_depth": depths, "dom_classes": topClasses, "skeleton": lines]
    }
}

// MARK: - 從系統讀（輔助使用）

/// 一次取樣的結果。
enum CallSample {
    case notTrusted
    case idle(String)                                        // 沒有會議 App 在跑、或沒有會議視窗：正常，不算失敗
    case reading(app: CallApp, windows: [CallWindow], truncated: Bool, seconds: Double)
    case failed(String)                                      // 讀取逾時、App 沒回應等
}

/// 為了讀別的 App 而打開的輔助使用設定（AXManualAccessibility、AXEnhancedUserInterface）。
/// 只在原本是關的時候才打開並記下來；restore() 同步關回去，之後也不會再打開任何東西。任何執行緒都可以呼叫。
/// 讀不到原值（App 不支援讀這個屬性）時當成原本是關的。
final class AXSwitches: @unchecked Sendable {
    struct Target {
        let key: String
        let get: () -> Bool?
        let set: (Bool) -> Bool
    }

    private let lock = NSLock()
    private var closed = false
    private var seen = Set<String>()
    private var turnedOn = [Target]()

    /// 回傳這次有沒有真的打開（原本就開著、處理過了、已經收尾都是 false）。
    @discardableResult func turnOn(_ t: Target) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !closed, seen.insert(t.key).inserted else { return false }
        if t.get() == true { return false }   // 原本就開著（例如螢幕閱讀器開的）：不碰，結束時也不關
        guard t.set(true) else { return false }
        turnedOn.append(t)
        return true
    }

    /// 把打開過的關回原本的「關」；回傳關了幾個。
    @discardableResult func restore() -> Int {
        lock.lock()
        closed = true
        let list = turnedOn
        turnedOn = []
        lock.unlock()
        for t in list.reversed() { _ = t.set(false) }
        return list.count
    }

    var openCount: Int { lock.lock(); defer { lock.unlock() }; return turnedOn.count }

    static func ax(_ element: AXUIElement, _ attribute: String, key: String, timeout: Float) -> Target {
        Target(key: key + "/" + attribute, get: {
            AXUIElementSetMessagingTimeout(element, timeout)
            var v: AnyObject?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &v) == .success else { return nil }
            return (v as? NSNumber)?.boolValue
        }, set: { on in
            AXUIElementSetMessagingTimeout(element, timeout)
            return AXUIElementSetAttributeValue(element, attribute as CFString, on ? kCFBooleanTrue : kCFBooleanFalse) == .success
        })
    }
}

/// 真的去讀 Teams／Zoom／瀏覽器的視窗。每一個元素的每一次讀取都先設 0.25 秒逾時（AXUIElementSetMessagingTimeout
/// 只對設定的那個元素有效，子元素要各自設）；整次讀取超過時間上限就放棄這一次，不回傳讀到一半的結果。
final class AXCallSampler {
    static let teamsIDs = ["com.microsoft.teams2", "com.microsoft.teams"]
    static let zoomIDs = ["us.zoom.xos"]
    static let browserIDs = ["com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser", "com.apple.Safari"]
    static let chromium: Set<String> = ["com.google.Chrome", "company.thebrowser.Browser", "com.microsoft.edgemac", "com.brave.Browser"]
    static let callControls: Set<String> = ["leave", "leave call", "hang up", "end call", "mute mic", "unmute mic", "離開", "掛斷", "結束通話", "退出", "靜音", "取消靜音"]
    static let keys = [kAXRoleAttribute, kAXSubroleAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute,
                       kAXIdentifierAttribute, "AXDOMClassList", kAXChildrenAttribute] as [String]

    /// 為了讀 Chrome 裡的 Meet，要不要另外打開 AXEnhancedUserInterface（螢幕閱讀器用的全域模式，會讓 Chrome 的視窗動畫
    /// 與其他視窗管理工具變慢或不正常）。預設關；要試的話：`defaults write ai.nelsen.ownvoice meetingSpeakerWatchEnhancedUI -bool YES`。
    static var enhancedUIDefault: Bool { UserDefaults.standard.bool(forKey: "meetingSpeakerWatchEnhancedUI") }

    let switches = AXSwitches()
    let enhancedUI: Bool
    let elementTimeout: Float = 0.25

    init(enhancedUI: Bool = AXCallSampler.enhancedUIDefault) { self.enhancedUI = enhancedUI }

    /// 錄音結束（含 App 結束）時呼叫：同步把動過的設定關回去。可以從任何執行緒呼叫，重複呼叫沒關係。
    func reset() { switches.restore() }

    func sample(deadline: Date) -> CallSample {
        guard AXIsProcessTrusted() else { return .notTrusted }
        let started = Date()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var candidates: [(CallApp, NSRunningApplication)] = []
        for id in Self.teamsIDs { NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach { candidates.append((.teams, $0)) } }
        for id in Self.zoomIDs { NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach { candidates.append((.zoom, $0)) } }
        for id in Self.browserIDs { NSRunningApplication.runningApplications(withBundleIdentifier: id).forEach { candidates.append((.meet, $0)) } }
        guard !candidates.isEmpty else { return .idle("not-running") }
        candidates.sort { a, _ in a.1.processIdentifier == front }
        var sawTimeout = false
        for (kind, running) in candidates {
            if Date() > deadline { return .failed("deadline") }
            let pid = running.processIdentifier
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, elementTimeout)
            let id = running.bundleIdentifier ?? ""
            // Teams（Electron）要先請它建出網頁的介面樹，不然看不到「離開」按鈕，也就認不出會議視窗。
            // 只在原本是關的時候打開，錄音結束時關回去（面對面會議時 Teams 開著也會設，見 docs/MEETING.md）。
            if kind == .teams {
                switches.turnOn(AXSwitches.ax(app, "AXManualAccessibility", key: "\(pid)", timeout: elementTimeout))
            }
            var raw: AnyObject?
            let err = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw)
            if err == .cannotComplete { sawTimeout = true; continue }
            guard err == .success, let all = raw as? [AXUIElement] else { continue }
            let wins: [AXUIElement]
            switch kind {
            case .zoom:
                wins = all.filter { w in
                    let ident = text(w, kAXIdentifierAttribute) ?? "", title = text(w, kAXTitleAttribute) ?? ""
                    return ident.hasPrefix("zm.meeting") || title.hasPrefix("Zoom Meeting") || title.hasPrefix("Zoom Webinar") || title.hasPrefix("Zoom 會議") || title == "zoom floating video window"
                }
            case .teams:
                wins = all.filter { hasCallControl($0, deadline: deadline) }
            case .meet:
                wins = all.filter { w in (text(w, kAXTitleAttribute) ?? "").range(of: #"\bMeet\b"#, options: .regularExpression) != nil }
                if !wins.isEmpty, Self.chromium.contains(id) {
                    // Chrome 系瀏覽器只在輔助工具要求時才建網頁的介面樹。預設只用 AXManualAccessibility（只影響這個 App 的
                    // 介面樹，不改全域模式）；AXEnhancedUserInterface 要另外打開設定才用。都在結束錄音時關回去。
                    switches.turnOn(AXSwitches.ax(app, "AXManualAccessibility", key: "\(pid)", timeout: elementTimeout))
                    if enhancedUI { switches.turnOn(AXSwitches.ax(app, "AXEnhancedUserInterface", key: "\(pid)", timeout: elementTimeout)) }
                    for w in wins.prefix(4) {
                        switches.turnOn(AXSwitches.ax(w, "AXManualAccessibility", key: "\(pid)/w\(CFHash(w))", timeout: elementTimeout))
                    }
                }
            }
            guard !wins.isEmpty else { continue }
            var budget = kind == .zoom ? 1500 : 4000
            var truncated = false
            let out = wins.prefix(4).map { w -> CallWindow in
                let tree = copy(w, depth: 0, maxDepth: kind == .zoom ? 14 : 40, budget: &budget, deadline: deadline, truncated: &truncated, zoom: kind == .zoom)
                return CallWindow(title: text(w, kAXTitleAttribute), tree: tree)
            }
            // 超過這一次的時間上限：讀到一半的不算，放棄這一次
            if Date() > deadline { return .failed("over-budget") }
            return .reading(app: kind, windows: out, truncated: truncated, seconds: Date().timeIntervalSince(started))
        }
        return sawTimeout ? .failed("app-not-responding") : .idle("no-call-window")
    }

    private func text(_ e: AXUIElement, _ key: String) -> String? {
        AXUIElementSetMessagingTimeout(e, elementTimeout)
        var v: AnyObject?
        guard AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success, let s = v as? String, !s.isEmpty else { return nil }
        return s.count > 300 ? String(s.prefix(300)) : s
    }

    private func isCallControl(_ e: AXUIElement) -> Bool {
        if text(e, "AXDOMIdentifier") == "hangup-button" { return true }
        for key in [kAXDescriptionAttribute, kAXTitleAttribute] as [String] {
            if let s = text(e, key) {
                let plain = s.replacingOccurrences(of: #"\s*[(（][^)）]*[)）]\s*$"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces).lowercased()
                if Self.callControls.contains(plain) { return true }
            }
        }
        return false
    }

    /// 視窗裡有沒有只有通話才有的按鈕（離開、靜音）。先用 Chromium 的一次搜尋，不行再走最多 1500 個元素。
    private func hasCallControl(_ w: AXUIElement, deadline: Date) -> Bool {
        AXUIElementSetMessagingTimeout(w, elementTimeout)
        let predicate: [String: Any] = ["AXSearchKey": "AXButtonSearchKey", "AXResultsLimit": 500, "AXDirection": "AXDirectionNext",
                                        "AXImmediateDescendantsOnly": false, "AXVisibleOnly": false]
        var found: AnyObject?
        if AXUIElementCopyParameterizedAttributeValue(w, "AXUIElementsForSearchPredicate" as CFString, predicate as CFTypeRef, &found) == .success,
           let buttons = found as? [AXUIElement], buttons.contains(where: isCallControl) { return true }
        var left = 1500, queue = [w]
        while !queue.isEmpty, left > 0, Date() < deadline {
            let e = queue.removeFirst(); left -= 1
            let role = text(e, kAXRoleAttribute) ?? ""
            if (role == "AXButton" || role == "AXMenuItem" || role == "AXCheckBox"), isCallControl(e) { return true }
            var kids: AnyObject?
            AXUIElementSetMessagingTimeout(e, elementTimeout)
            if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let k = kids as? [AXUIElement] { queue.append(contentsOf: k) }
        }
        return false
    }

    private func copy(_ e: AXUIElement, depth: Int, maxDepth: Int, budget: inout Int, deadline: Date, truncated: inout Bool, zoom: Bool) -> CallNode {
        budget -= 1
        AXUIElementSetMessagingTimeout(e, elementTimeout)   // 只對這個元素有效，所以每個都設
        var raw: CFArray?
        AXUIElementCopyMultipleAttributeValues(e, Self.keys as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        let vals = (raw as? [AnyObject]) ?? []
        func at(_ i: Int) -> AnyObject? {
            guard i < vals.count else { return nil }
            let v = vals[i]
            if CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetType(v as! AXValue) == .axError { return nil }
            return v
        }
        func str(_ i: Int) -> String? {
            guard let s = at(i) as? String, !s.isEmpty else { return nil }
            return s.count > 300 ? String(s.prefix(300)) : s
        }
        let role = str(0) ?? ""
        var n = CallNode(role: role, subrole: str(1), desc: str(2), title: str(3))
        // 別人在打的字（輸入框）一律不抄
        if role != "AXTextField" && role != "AXTextArea" { n.value = str(4) }
        n.ident = str(5)
        if let c = at(6) as? [String] { n.classes = Array(c.prefix(20)) }
        // Zoom 的視訊格說明已經講完一切，底下是按鈕
        if zoom, role == "AXTabGroup", let d = n.desc, d.contains(",") { return n }
        guard depth < maxDepth, let kids = at(7) as? [AXUIElement], !kids.isEmpty else { return n }
        for k in kids {
            if budget <= 0 || Date() > deadline { truncated = true; break }
            n.kids.append(copy(k, depth: depth + 1, maxDepth: maxDepth, budget: &budget, deadline: deadline, truncated: &truncated, zoom: zoom))
        }
        return n
    }
}

// MARK: - 錄音中定時記錄

/// 在自己的背景佇列上每 1.5 秒讀一次；沒有會議 App 時每 5 秒看一次。
/// 每次讀取有 1 秒上限（每個元素的讀取另有 0.25 秒逾時，所以最晚約 1.25 秒放棄）；連續失敗 5 次（或沒有輔助使用權限）
/// 就自己停，整場不再讀。任何錯誤都不往外丟、不碰錄音。
final class MeetingSpeakerWatch: @unchecked Sendable {
    struct Config {
        var interval: TimeInterval = 1.5
        var idleInterval: TimeInterval = 5
        var readBudget: TimeInterval = 1.0
        var maxConsecutiveFailures = 5
        var diagnosticsEvery: TimeInterval = 30
        var structureSamplesPerApp = 2
    }

    static let timelineFile = "speaker-timeline.jsonl"
    static let diagnosticsFile = "speaker-watch.json"
    /// `defaults write ai.nelsen.ownvoice meetingSpeakerWatchDisabled -bool YES` 可以整個關掉。
    static var enabled: Bool { !UserDefaults.standard.bool(forKey: "meetingSpeakerWatchDisabled") }

    let directory: URL
    let config: Config
    private let queue = DispatchQueue(label: "ownvoice.meeting.speaker-watch", qos: .utility)
    private let sampler: (Date) -> CallSample
    private let resetSampler: () -> Void
    private let clock: () -> UInt64
    private let report: (String) -> Void
    /// 與會名單有變化時（在背景佇列上呼叫）：給會議面板問「也在場嗎？」。名字只在記憶體裡傳，不另外存。start() 之前設好。
    var onRoster: (([String], String?) -> Void)?
    private let startedHost: UInt64
    private let startedAt = Date()

    // 以下只在 queue 上讀寫
    private var finished = false
    private var stopReason: String?
    private var consecutiveFailures = 0
    private var maxConsecutive = 0
    private var ticks = 0
    private var idle = [String: Int]()
    private var errors = [String: Int]()
    private var trusted: Bool?
    private var apps = [String: [String: Int]]()
    private var structures = [[String: Any]]()
    private var lastStructure = [String: [String: Any]]()
    private var lastSpeaking = [String: [String]]()
    private var lastRoster = [String: [String]]()
    private var lastMe = [String: String]()
    private var timeline: FileHandle?
    private var lastDiagnostics = Date.distantPast
    private var rows = 0

    init(directory: URL, config: Config = Config(), sampler: ((Date) -> CallSample)? = nil, reset: (() -> Void)? = nil,
         clock: @escaping () -> UInt64 = HostClock.now, report: @escaping (String) -> Void = { _ in }) {
        self.directory = directory
        self.config = config
        if let sampler {
            self.sampler = sampler
            self.resetSampler = reset ?? {}
        } else {
            let ax = AXCallSampler()
            self.sampler = { ax.sample(deadline: $0) }
            self.resetSampler = { ax.reset() }
        }
        self.clock = clock
        self.report = report
        self.startedHost = clock()
    }

    func start() { queue.async { self.loop() } }

    /// 錄音結束時呼叫。對其他 App 動過的設定在這裡「同步」關回去（呼叫的執行緒上，不排隊等正在進行的讀取），
    /// 之後的讀取也不會再打開。檔案收尾排在背景；wait > 0（App 要結束時）就最多等這麼久讓檔案寫完。
    func stop(reason: String = "meeting_stopped", wait: TimeInterval = 0) {
        resetSampler()
        guard wait > 0 else { queue.async { self.finish(reason) }; return }
        let done = DispatchSemaphore(value: 0)
        queue.async { self.finish(reason); done.signal() }
        _ = done.wait(timeout: .now() + wait)
    }

    /// 測試用：在佇列上同步跑一步，回傳下一次要等多久（停了就是 nil）。
    func stepForTesting(_ sample: CallSample) -> TimeInterval? { queue.sync { handle(sample) } }
    func stopForTesting(reason: String = "test") { queue.sync { finish(reason) } }

    private func loop() {
        guard !finished else { return }
        let sample = sampler(Date().addingTimeInterval(config.readBudget))
        guard let delay = handle(sample) else { return }
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in self?.loop() }
    }

    /// 處理一次取樣；回傳下一次的間隔，nil 代表已經停了。
    private func handle(_ sample: CallSample) -> TimeInterval? {
        guard !finished else { return nil }
        ticks += 1
        var delay = config.interval
        switch sample {
        case .notTrusted:
            trusted = false
            finish("no_accessibility_permission")
            return nil
        case .idle(let why):
            trusted = true
            idle[why, default: 0] += 1
            consecutiveFailures = 0
            delay = why == "not-running" ? config.idleInterval : config.interval
        case .failed(let why):
            trusted = true
            errors[why, default: 0] += 1
            consecutiveFailures += 1
        case .reading(let app, let windows, let truncated, let seconds):
            trusted = true
            let reading = CallReader.read(app, windows)
            var stats = apps[app.rawValue] ?? [:]
            stats["readings", default: 0] += 1
            if truncated { stats["truncated", default: 0] += 1 }
            if !reading.speaking.isEmpty { stats["with_speaking", default: 0] += 1 }
            if !reading.participants.isEmpty { stats["with_participants", default: 0] += 1 }
            stats["max_participants"] = max(stats["max_participants"] ?? 0, reading.participants.count)
            stats["slowest_ms"] = max(stats["slowest_ms"] ?? 0, Int(seconds * 1000))
            if seconds > config.readBudget * 1.5 {
                errors["slow_read", default: 0] += 1
                consecutiveFailures += 1
            } else {
                consecutiveFailures = 0
            }
            var entry: [String: Any] = ["app": app.rawValue, "tick": ticks, "truncated": truncated]
            entry.merge(CallReader.structure(windows)) { a, _ in a }
            if (stats["structure_samples"] ?? 0) < config.structureSamplesPerApp {
                stats["structure_samples", default: 0] += 1
                structures.append(entry)
            }
            lastStructure[app.rawValue] = entry
            if record(app, reading) { stats["speaking_changes", default: 0] += 1 }
            apps[app.rawValue] = stats
            // 讀得慢的 App 就讀少一點，不佔電腦
            delay = max(config.interval, seconds * 2)
        }
        maxConsecutive = max(maxConsecutive, consecutiveFailures)
        if consecutiveFailures >= config.maxConsecutiveFailures {
            finish("too_many_failures")
            return nil
        }
        if Date().timeIntervalSince(lastDiagnostics) >= config.diagnosticsEvery { writeDiagnostics() }
        return delay
    }

    /// 有變化才寫一列；回傳「誰在講話」有沒有變。
    private func record(_ app: CallApp, _ r: CallReading) -> Bool {
        let key = app.rawValue
        if !r.participants.isEmpty, r.participants != lastRoster[key] || r.me != lastMe[key] {
            var row: [String: Any] = ["participants": Array(r.participants.prefix(80))]
            if let me = r.me { row["me"] = me }
            write(app, row)
            lastRoster[key] = r.participants; lastMe[key] = r.me
            onRoster?(Array(r.participants.prefix(80)), r.me)
        }
        let speaking = Array(r.speaking.prefix(20))
        guard speaking != (lastSpeaking[key] ?? []) else { return false }
        lastSpeaking[key] = speaking
        write(app, ["speaking": speaking])
        return true
    }

    private func write(_ app: CallApp?, _ fields: [String: Any]) {
        let host = clock()
        var row = fields
        row["host_ns"] = HostClock.nanos(host)
        row["t"] = (HostClock.seconds(from: startedHost, to: host) * 1000).rounded() / 1000
        if let app { row["app"] = app.rawValue }
        guard let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        if timeline == nil {
            let url = directory.appendingPathComponent(Self.timelineFile)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            timeline = try? FileHandle(forWritingTo: url)
            _ = try? timeline?.seekToEnd()
        }
        guard let timeline else { return }
        do {
            try timeline.write(contentsOf: data + Data("\n".utf8))
            rows += 1
        } catch {
            errors["timeline_write", default: 0] += 1
        }
    }

    private func finish(_ reason: String) {
        guard !finished else { return }
        finished = true
        stopReason = reason
        // 「誰在講話」在停的那一刻結束，會後讀的時候才知道最後一段到哪
        for (key, names) in lastSpeaking where !names.isEmpty { write(CallApp(rawValue: key), ["speaking": [String](), "event": "stopped"]) }
        try? timeline?.close(); timeline = nil
        resetSampler()
        writeDiagnostics()
        let readings = apps.values.reduce(0) { $0 + ($1["readings"] ?? 0) }
        report("stop=\(reason) ticks=\(ticks) readings=\(readings) rows=\(rows) errors=\(errors.values.reduce(0, +))")
    }

    private func writeDiagnostics() {
        lastDiagnostics = Date()
        let iso = ISO8601DateFormatter()
        var obj: [String: Any] = ["version": 1, "started": iso.string(from: startedAt), "ticks": ticks, "timeline_rows": rows,
                                  "apps": apps, "idle": idle, "errors": errors, "max_consecutive_failures": maxConsecutive,
                                  "structures": structures + Array(lastStructure.values),
                                  "note": "只有結構：元素角色、層級、數量、DOM class；名字與文字都換成「‹字數›」。"]
        obj["accessibility_trusted"] = trusted.map { $0 as Any } ?? NSNull()
        if finished { obj["stopped"] = iso.string(from: Date()); obj["stop_reason"] = stopReason ?? "" }
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) else { return }
        let url = directory.appendingPathComponent(Self.diagnosticsFile)
        try? data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
