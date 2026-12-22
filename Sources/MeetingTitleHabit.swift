import Foundation

// 替還沒命名的會議「擬」一個名字，而且照使用者自己取過的標題學習慣（有沒有帶日期、日期怎麼寫、放前面還是後面、
// 用什麼字隔開、結尾有沒有固定的詞）。純邏輯：不讀檔、不碰偏好設定、不存任何東西；每次都從現有的親手標題重新學。
// 機器只擬，不自己改名：真的寫進 title.json 只有使用者點「用這個名字」或在輸入框按 Enter 的時候。

struct MeetingTitleHabit: Equatable {
    /// 一個親手取過的標題，連同那場會議開始的日期（沒有日期就不拿來學日期）。
    struct Sample: Equatable {
        let title: String
        let date: Date?
        init(title: String, date: Date?) { self.title = title; self.date = date }
    }

    /// 認得的日期寫法。宣告順序＝同樣長度時誰先比。
    enum DateStyle: String, CaseIterable, Hashable {
        case isoDash        // 2026-12-17
        case slashYear      // 2026/12/17
        case dotYear        // 2026.12.17
        case compactYear    // 20261217
        case compactShort   // 261217
        case slashShort     // 12/17、1/5（月、日不補零）
        case slashPadded    // 12/17、01/05（月、日補零）
        case dashShort      // 12-17
        case chinese        // 12月17日
        case compactMonthDay // 1217

        func render(year: Int, month: Int, day: Int) -> String {
            switch self {
            case .isoDash: return String(format: "%04d-%02d-%02d", year, month, day)
            case .slashYear: return String(format: "%04d/%02d/%02d", year, month, day)
            case .dotYear: return String(format: "%04d.%02d.%02d", year, month, day)
            case .compactYear: return String(format: "%04d%02d%02d", year, month, day)
            case .compactShort: return String(format: "%02d%02d%02d", year % 100, month, day)
            case .slashShort: return "\(month)/\(day)"
            case .slashPadded: return String(format: "%02d/%02d", month, day)
            case .dashShort: return String(format: "%02d-%02d", month, day)
            case .chinese: return "\(month)月\(day)日"
            case .compactMonthDay: return String(format: "%02d%02d", month, day)
            }
        }
    }

    enum Position: Hashable { case prefix, suffix }

    struct DateHabit: Hashable {
        let style: DateStyle
        let position: Position
        /// 日期跟其他字之間的分隔字元（可以是空的）。
        let separator: String
    }

    /// 有用到的標題筆數（0＝還沒學過任何習慣）。
    let learned: Int
    let date: DateHabit?
    /// 結尾固定的詞（「會議」「週會」）；沒有就不加。
    let suffix: String?
    /// 中間可變的部分跟結尾詞之間的字（「Mike 會議」的那個空白）；沒學到就照字的種類猜。
    let suffixGap: String?
    private let calendar: Calendar

    static let maxSamples = 12
    static let defaultSuffix = "會議"
    /// 引擎 set-title 收的字數上限；擬的名字一定不超過。
    static let maxLength = 80
    /// 常見的泛稱結尾（自己列的一份）：出現在標題最後面就算習慣，不用重複出現。長的先比。
    static let genericSuffixes: [String] = [
        "會議", "週會", "周會", "月會", "例會", "晨會", "站會", "討論", "訪談", "通話", "面談", "電話", "檢討", "簡報", "對談",
        "meeting", "sync", "call", "standup", "1:1", "1on1",
    ].sorted { $0.count > $1.count }

    static var empty: MeetingTitleHabit { MeetingTitleHabit(samples: []) }

    // MARK: - 學

    init(samples: [Sample], calendar: Calendar = .current) {
        self.calendar = calendar
        let parsed = samples.prefix(Self.maxSamples).compactMap { Self.parse($0, calendar: calendar) }
        learned = parsed.count

        // 日期：多數的標題有帶（而且數字真的是那場的日期）才跟著帶；一樣多就看最近的那一筆
        let dated = parsed.compactMap(\.date)
        let useDate = dated.count * 2 > parsed.count || (dated.count * 2 == parsed.count && !parsed.isEmpty && parsed[0].date != nil)
        if useDate, let top = Self.mostCommon(dated.map { DateHabit(style: $0.style, position: $0.position, separator: "") }) {
            // 隔開的字只看「日期後面還有別的字」的標題；範本只有日期（例如「261219」）時日期後面補一個空白，不然會黏在名字上
            let withContent = parsed.compactMap { p -> String? in
                guard let d = p.date, d.style == top.style, d.position == top.position, !p.variable.isEmpty || p.suffix != nil else { return nil }
                return d.separator
            }
            date = DateHabit(style: top.style, position: top.position, separator: Self.mostCommon(withContent) ?? " ")
        } else {
            date = nil
        }

        // 結尾：
        //  (a) 常見的泛稱（會議、週會、meeting…）出現一次就算，但要占三分之一以上；
        //  (b) 不是泛稱的最後一個詞，要有三筆以上、占六成以上，而且那幾筆除了日期跟這個詞之外還有別的內容（不然同一個人的名字會被當成結尾）。
        var counts: [String: (count: Int, text: String, order: Int, generic: Bool)] = [:]
        for (order, p) in parsed.enumerated() {
            guard let s = p.suffix else { continue }
            if !s.generic && p.variable.isEmpty { continue }
            let key = s.text.lowercased()
            var entry = counts[key] ?? (0, s.text, order, s.generic)
            entry.count += 1
            counts[key] = entry
        }
        let picked = counts.values
            .filter { entry in
                if entry.generic { return entry.count * 3 >= max(1, parsed.count) }
                return parsed.count >= 3 && entry.count >= 3 && entry.count * 10 >= parsed.count * 6
            }
            .sorted { ($0.count, -$0.order) > ($1.count, -$1.order) }
            .first
        suffix = picked?.text
        if let picked {
            let key = picked.text.lowercased()
            let gaps = parsed.compactMap { p -> String? in
                guard let s = p.suffix, s.text.lowercased() == key, !p.variable.isEmpty else { return nil }
                return s.gap
            }
            suffixGap = Self.mostCommon(gaps)
        } else {
            suffixGap = nil
        }
    }

    /// 最常出現的那個（一樣多就取最前面、也就是最近的）。
    private static func mostCommon<T: Hashable>(_ items: [T]) -> T? {
        var counts: [T: Int] = [:], firstSeen: [T: Int] = [:]
        for (i, item) in items.enumerated() {
            counts[item, default: 0] += 1
            if firstSeen[item] == nil { firstSeen[item] = i }
        }
        return counts.max { a, b in
            a.value != b.value ? a.value < b.value : (firstSeen[a.key] ?? 0) > (firstSeen[b.key] ?? 0)
        }?.key
    }

    private struct Parsed {
        var date: DateHabit?
        var variable: String
        var suffix: (text: String, generic: Bool, gap: String)?
    }

    /// 日期前後、可變部分與結尾詞之間常見的分隔字元：空白與標點符號。
    private static func isSeparator(_ c: Character) -> Bool {
        c.isWhitespace || c.isPunctuation || c.isSymbol
    }

    private static func parse(_ sample: Sample, calendar: Calendar) -> Parsed? {
        guard let title = clean(sample.title, limit: 60) else { return nil }
        var rest = title
        var dateHabit: DateHabit?
        if let day = sample.date {
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            if let y = c.year, let m = c.month, let d = c.day {
                // 長的先比；數字必須真的是那場會議當天的日期（寫成什麼樣子都照那一天算出來再找）
                let styles = DateStyle.allCases.enumerated()
                    .map { (style: $0.element, text: $0.element.render(year: y, month: m, day: d), order: $0.offset) }
                    .sorted { $0.text.count != $1.text.count ? $0.text.count > $1.text.count : $0.order < $1.order }
                for item in styles {
                    if let found = splitDate(title, item.text) {
                        rest = found.rest
                        dateHabit = DateHabit(style: item.style, position: found.position, separator: found.separator)
                        break
                    }
                }
            }
        }
        if dateHabit == nil { rest = stripLooseDate(title) }
        // 結尾詞：先看常見的泛稱
        for word in genericSuffixes {
            guard let range = rest.range(of: word, options: [.caseInsensitive, .backwards, .anchored]) else { continue }
            // 英文詞前面要是分隔（Async 結尾的 sync 不算）
            if word.first?.isASCII == true, word.first?.isLetter == true, let before = rest[..<range.lowerBound].last, before.isLetter { continue }
            let head = String(rest[..<range.lowerBound])
            let gap = trailingSeparator(head)
            let variable = String(head.dropLast(gap.count)).trimmingCharacters(in: .whitespaces)
            return Parsed(date: dateHabit, variable: variable, suffix: (String(rest[range]), true, gap.count <= 3 ? gap : " "))
        }
        // 不是泛稱：最後一個以空白隔開的詞（要在別的標題重複出現才算）
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if let last = tokens.last, last.count >= 2, !last.allSatisfy({ isSeparator($0) || $0.isNumber }) {
            return Parsed(date: dateHabit, variable: tokens.dropLast().joined(separator: " "), suffix: (last, false, " "))
        }
        return Parsed(date: dateHabit, variable: rest, suffix: nil)
    }

    private static func trailingSeparator(_ text: String) -> String {
        var out = ""
        for c in text.reversed() { if isSeparator(c) { out.insert(c, at: out.startIndex) } else { break } }
        return out
    }

    /// 標題是不是以（或結尾於）這一串日期字開頭：日期旁邊不能緊接另一個數字；回傳剩下的字與分隔字元。
    private static func splitDate(_ title: String, _ stamp: String) -> (rest: String, position: Position, separator: String)? {
        if title.hasPrefix(stamp) {
            let tail = String(title.dropFirst(stamp.count))
            if let first = tail.first, first.isNumber { return nil }
            let sep = String(tail.prefix { isSeparator($0) })
            if sep.count <= 4 { return (String(tail.dropFirst(sep.count)).trimmingCharacters(in: .whitespaces), .prefix, sep) }
        }
        if title.hasSuffix(stamp) {
            let head = String(title.dropLast(stamp.count))
            if let last = head.last, last.isNumber { return nil }
            let sep = trailingSeparator(head)
            if sep.count <= 4 { return (String(head.dropLast(sep.count)).trimmingCharacters(in: .whitespaces), .suffix, sep) }
        }
        return nil
    }

    /// 數字對不上那場日期的標題：日期不拿來學，但邊邊上那串「像日期的字」也不能被當成結尾詞。
    private static func stripLooseDate(_ title: String) -> String {
        let patterns = [#"^\d{4}[-/.]\d{1,2}[-/.]\d{1,2}[\s\p{P}]*"#, #"[\s\p{P}]*\d{4}[-/.]\d{1,2}[-/.]\d{1,2}$"#,
                        #"^\d{6}(\d{2})?[\s\p{P}]*"#, #"[\s\p{P}]*\d{6}(\d{2})?$"#,
                        #"^\d{1,2}[/-]\d{1,2}[\s\p{P}]*"#, #"[\s\p{P}]*\d{1,2}[/-]\d{1,2}$"#,
                        #"^\d{1,2}月\d{1,2}日[\s\p{P}]*"#, #"[\s\p{P}]*\d{1,2}月\d{1,2}日$"#]
        var text = title
        for p in patterns {
            if let r = text.range(of: p, options: .regularExpression) { text.removeSubrange(r) }
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - 擬

    /// 整理好的標題建議。people：已確認名字的與會者（扣掉使用者自己）；topic：引擎的標題或重點標題。
    /// 沒有東西可以擬（例如沒學過、沒人名、沒主題）就是 nil，畫面照舊顯示「會議」。
    func suggest(date day: Date?, people: [String], topic: String?) -> String? {
        let all = Self.dedupe(people.compactMap { Self.clean($0, limit: 40) })
        let topicText = topic.flatMap { Self.clean($0, limit: 24) }
        // 先兩位、太長就只留一位，再太長才把名字截短；結果一定不超過 maxLength
        var tries = [all.prefix(2).joined(separator: "、")]
        if all.count > 1 { tries.append(all[0]) }
        for names in tries {
            if let text = compose(names: names, theme: topicText, date: day), text.unicodeScalars.count <= Self.maxLength { return text }
        }
        var names = tries.last ?? "", theme = topicText
        while let text = compose(names: names, theme: theme, date: day), text.unicodeScalars.count > Self.maxLength {
            if names.count > 1 { names = String(names.dropLast()).trimmingCharacters(in: .whitespaces) }
            else if names.isEmpty, let t = theme, t.count > 1 { theme = String(t.dropLast()) }
            else { return String(String(text.unicodeScalars.prefix(Self.maxLength))) }
        }
        return compose(names: names, theme: theme, date: day)
    }

    private func compose(names: String, theme: String?, date day: Date?) -> String? {
        // 還沒學過任何習慣：有人名用「人名 會議」，沒有人名才用主題，都沒有就不擬
        if learned == 0 {
            if !names.isEmpty { return Self.attach(names, Self.defaultSuffix, gap: " ") }
            return theme
        }
        var core = ""
        if !names.isEmpty {
            core = suffix.map { Self.attach(names, $0, gap: suffixGap) } ?? names
        } else if let theme {
            core = theme                                   // 有主題就不再加結尾詞
        } else if let suffix {
            core = suffix
        }
        guard !core.isEmpty else { return nil }
        var stamp: String?
        if date != nil, let day {
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            if let y = c.year, let m = c.month, let d = c.day { stamp = date?.style.render(year: y, month: m, day: d) }
        }
        // 沒有人名也沒有主題、又沒有日期：只剩一個結尾詞，不算建議（畫面照舊顯示「會議」）
        if names.isEmpty && theme == nil && stamp == nil { return nil }
        guard let habit = date, let stamp else { return core }
        return habit.position == .prefix ? stamp + habit.separator + core : core + habit.separator + stamp
    }

    /// 名字接結尾詞；名字本身就是（或已經以）那個詞結尾就不再接一次。
    private static func attach(_ names: String, _ suffix: String, gap: String?) -> String {
        if names.lowercased().hasSuffix(suffix.lowercased()) { return names }
        return names + (gap ?? joiner(names, suffix)) + suffix
    }

    /// 人名跟結尾詞之間沒學過就照字的種類猜：英文字旁邊空一格，中文直接接。
    private static func joiner(_ variable: String, _ suffix: String) -> String {
        let latinSide = (variable.last?.isASCII == true) || (suffix.first?.isASCII == true)
        return latinSide ? " " : ""
    }

    private static func dedupe(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names.filter { seen.insert($0.lowercased()).inserted }
    }

    /// 與會者名字：已確認（認得聲音或取過名字）而且不是使用者自己的那幾位。
    static func confirmedNames(_ people: [MeetingPersonTag]) -> [String] {
        people.filter { $0.status == "recognized" || $0.status == "named" }.map(\.display)
    }

    /// 空白與怪字元：換行與定位字元當空白、控制字元與零寬字元拿掉、連續空白併成一個；空的或太長（不像名字或標題）回 nil。
    static func clean(_ raw: String, limit: Int) -> String? {
        var scalars = String.UnicodeScalarView()
        for s in raw.unicodeScalars {
            switch s.properties.generalCategory {
            case .control where s == "\n" || s == "\r" || s == "\t": scalars.append(" ")
            case .control, .format, .surrogate, .privateUse, .unassigned: continue
            case .lineSeparator, .paragraphSeparator: scalars.append(" ")
            default: scalars.append(s)
            }
        }
        let text = String(scalars).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty, text.count <= limit else { return nil }
        return text
    }
}

// MARK: - 從清單學習慣、替整理好面板擬名字

extension MeetingTitleHabit {
    /// 從清單裡「使用者親手取過標題」的場次學習慣（最近的在前，最多 12 筆）。
    init(sessions: [MeetingSummary], calendar: Calendar = .current) {
        let samples = sessions.filter { $0.titleSource == "user" && !($0.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .sorted { ($0.started ?? .distantPast) > ($1.started ?? .distantPast) }
            .prefix(Self.maxSamples)
            .map { Sample(title: $0.title ?? "", date: $0.started) }
        self.init(samples: Array(samples), calendar: calendar)
    }

    /// 整理好面板用：跑一次 sessions 指令，替這一場（還沒命名的）擬名字。已命名、不在清單、指令失敗都是 nil。
    /// 主題要讀檔，放在背景執行緒。
    static func suggestion(folder: URL, commands: MeetingCommandRunning) async -> String? {
        let meetings = folder.deletingLastPathComponent()
        let result = await commands.run(MeetingLibrary.command("sessions"))
        guard result.ok else { return nil }
        let all = (result.json["sessions"] as? [[String: Any]] ?? []).map { MeetingSummary(row: $0, meetings: meetings) }
        guard let me = all.first(where: { $0.id == folder.lastPathComponent }), me.titleSource == "default", me.status == .ready else { return nil }
        let habit = MeetingTitleHabit(sessions: all)
        let names = confirmedNames(me.people)
        let topic: String? = names.isEmpty ? await Task.detached { MeetingFiles.topicHint(folder: folder) }.value : nil
        return habit.suggest(date: me.started, people: names, topic: topic)
    }
}
