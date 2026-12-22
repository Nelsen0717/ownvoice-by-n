"""Auditable speech repairs before punctuation generation.

Edits are limited to local, explicit repairs. The final value must be present
in the utterance; we never ask the small language model to invent it. Quoted
speech, code and links are left alone. Original transcripts stay in history.
"""
import re

NUMBER = r"(?:[-−+負正])?(?:[0-9]{1,3}(?:,[0-9]{3})+(?:\.[0-9]+)?|[0-9]+(?:\.[0-9]+)?|[零〇一二兩三四五六七八九十百千萬億]+(?:點[零〇一二兩三四五六七八九]+)?)"
UNIT = r"(?:萬元|千元|元|塊錢|塊|點半|點|分鐘|小時|天|週|月|號|年|個|份|人|%|％)"
SEP = r"[ \t，,、]*"
REPAIR_SEP = r"[ \t，,、。]*"
MARKER = r"(?:[啊喔哦欸]不是|[啊喔哦欸]?[，,、 \t]*(?:不對|我說錯了|更正一下|更正|我是說))"
PROTECTED = re.compile(r'(```[\s\S]*?```|`[^`\n]*`|https?://[^\s，。！？]+|「[^」]*」|『[^』]*』|“[^”]*”|"[^"\n]*")')


def protected_spans(text):
    """Complete protected passages plus an unfinished quote through the end."""
    spans = [m.span() for m in PROTECTED.finditer(text)]
    opening, expected = None, None
    closers = {"'": "'", '「': '」', '『': '』', '“': '”', '"': '"', '`': '`', '```': '```'}
    for match in re.finditer(r"```|`|[「」『』“”\"']", text):
        token = match.group()
        if token == "'":
            prev = text[match.start()-1:match.start()] if match.start() else ''
            after = text[match.end():match.end()+1]
            # Apostrophes inside words and possessives are not quote openings.
            if re.fullmatch('[A-Za-z0-9]', prev) and (not expected or re.fullmatch('[A-Za-z0-9]', after)):
                continue
        if expected:
            if token == expected:
                spans.append((opening, match.end()))
                opening, expected = None, None
        elif token in closers:
            opening, expected = match.start(), closers[token]
    if expected:
        spans.append((opening, len(text)))
    merged = []
    for start, end in sorted(spans):
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(end, merged[-1][1]))
        else:
            merged.append((start, end))
    return merged


def map_unprotected(text, transform):
    parts, start = [], 0
    for left, right in protected_spans(text) + [(len(text), len(text))]:
        parts.extend((transform(text[start:left]), text[left:right]))
        start = right
    return ''.join(parts)


def _same_unit(a, b):
    # Keep the speaker's final wording. These are aliases, never conversions
    # between currencies, scales (元/萬元), or dimensions (點/小時).
    aliases = {'塊': '元', '塊錢': '元', '點半': '點', '％': '%'}
    return not a or not b or aliases.get(a, a) == aliases.get(b, b)


def _qualifies_another_role(tail):
    # "50元只是訂金" / "Grok Bot只是備用工具" introduces a qualified
    # fact, not an unconditional replacement for the preceding slot.
    # Existing character conversion can spell 四只是 as 四隻是.
    return re.match(r"\s*(?:[只隻](?:不過)?是|僅(?:僅)?是)", tail) is not None


def _segment(text, edits):
    def replace(pattern, substitution, kind):
        nonlocal text
        count = 0
        def changed(match):
            nonlocal count
            result = substitution(match) if callable(substitution) else match.expand(substitution)
            count += result != match[0]
            return result
        text = re.sub(pattern, changed, text)
        if count:
            edits.append({"kind": kind, "count": count})

    # Typography outside links/code; do not turn decimal/grouping commas into
    # Chinese commas or rewrite English sentences.
    replace(r"(?<=[\u3400-\u9fff]),|,(?=[\u3400-\u9fff])", "，", "punctuation")
    replace(r"(?<=[\u3400-\u9fff])[?!]", lambda m: {"?": "？", "!": "！"}[m[0]], "punctuation")
    replace(r"(^|[，,。！？\n])\s*(?:嗯+|呃+|額+)(?:[，,、 \t]+)", r"\1", "hesitation")

    # Hesitation between two discourse cues is removable; a demonstrative
    # pointing at an object (那個就是我要的) is not.
    replace(r"(然後|還有|所以)[，,、 \t]*(?:嗯|呃)+[，,、 \t]*(?=我想|我覺得|我希望|我們先|請幫我)", r"\1", "discourse_hesitation")
    # Restarts of grammatical openings can occur inside a longer sentence.
    # Keep emphatic adjectives, numbers and repeated instructions untouched.
    opening = r"(?:我想要|我想|我覺得|我希望|請幫我|我們先|比如說|就是說)"
    replace(rf"(?P<start>{opening})[，,、 \t]*(?:(?:嗯|呃|那個)[，,、 \t]*)?(?P=start)", r"\g<start>", "opening_restart")
    # An ASR copula restart is not the noun 是非 / 是非題.
    replace(r"就是[，,、 \t]*是(?=這|那|一(?:個|種)|因為|我們|他們|有|要|很|搭配|透過|用|做|把|在)", "就是", "copula_restart")

    # Same-slot repairs: old and new units must agree. Unit omission on one
    # side is allowed (五百，啊不是，五十元). A repair never swallows a clause.
    numeric = rf"(?P<old>{NUMBER})\s*(?P<unit1>{UNIT})?{REPAIR_SEP}{MARKER}{SEP}(?:應該是|是)?{SEP}(?P<new>{NUMBER})\s*(?P<unit2>{UNIT})?"
    def repair_number(m):
        a, b = m['unit1'], m['unit2']
        # Do not start inside an unsupported numeric expression or identifier.
        # The complete supported sign/grouping/decimal belongs to NUMBER.
        prefix = text[:m.start()]
        if re.search(r"[A-Za-z0-9零〇一二兩三四五六七八九十百千萬億負正+−-]$|[0-9零〇一二兩三四五六七八九][,.點]$|百分之$", prefix):
            return m[0]
        if not (a or b) or not _same_unit(a, b):
            return m[0]
        if _qualifies_another_role(text[m.end():]) or re.match(r"\s*(?:也|都|同樣|不|沒|未|太|很|是|[才纔]是|的)", text[m.end():]):
            return m[0]  # Criticizing both values is not choosing a replacement.
        if '。' in m[0] and re.match(r"\s*[^，,。！？；;\n\s]", text[m.end():]) and not re.match(r"\s*(?:才對|就好)(?:$|[，,。！？])", text[m.end():]):
            return m[0]  # Across sentences, require a complete replacement slot.
        # An unknown unit is not an omitted unit: 50美元 must not become
        # 50元美元, nor 50公斤 become 50元公斤. Leave uncertain repairs intact.
        if not b and re.match(r"[A-Za-z0-9\u3400-\u9fff]", text[m.end():].lstrip()):
            return m[0]
        return m['new'] + (b or a)
    replace(numeric, repair_number, "spoken_value_repair")
    def repair_weekday(m):
        prefix = re.split(r'[，,。！？\n]', text[:m.start()])[-1]
        if re.search(r'[不沒未別勿無]|禁止', prefix) or _qualifies_another_role(text[m.end():]) or re.match(r'\s*(?:也|都|同樣|不|沒|未|是|[才纔]是|的)', text[m.end():]):
            return m[0]
        return m['day'] + m['newday']
    replace(rf"(?P<day>星期|禮拜|週)[一二三四五六日天]{SEP}{MARKER}{SEP}(?:是|應該是)?{SEP}(?P=day)(?P<newday>[一二三四五六日天])", repair_weekday, "weekday_repair")
    # A product name may contain spaces: never repair only Code in Claude Code.
    name = r"(?:Claude[ \t]+Code|Grok[ \t]+Bot|Gemini[ \t]+CLI|Visual[ \t]+Studio[ \t]+Code|[A-Z][A-Za-z0-9.+_-]{1,30})"
    def repair_name(m):
        # An unknown multiword name must stay intact. A whitespace boundary
        # alone does not make Studio in Visual Studio an independent name,
        # nor Google in Google Meet a complete replacement.
        prior_word = re.search(r"([A-Za-z0-9.+_-]+)[ \t]+$", text[:m.start()])
        # Explicit English task verbs delimit the object too ("Please use
        # Claude Code"). All other adjacent Latin words remain part of the
        # uncertain name rather than being stranded by a partial rewrite.
        if ((prior_word and prior_word[1].lower() not in ('use', 'using', 'try', 'choose', 'select')) or
                re.match(r"[ \t]+[A-Za-z0-9]", text[m.end():])):
            return m[0]
        prefix = re.split(r'[，,。！？\n]', text[:m.start()])[-1]
        if re.search(r'[不沒未別勿無]|禁止', prefix) or _qualifies_another_role(text[m.end():]) or re.match(r'\s*(?:也|都|同樣|不|沒|未|是|[才纔]是|的)', text[m.end():]):
            return m[0]
        if '。' in m[0] and re.match(r"\s*[^，,。！？；;\n\s]", text[m.end():]):
            return m[0]
        return m[1]
    replace(rf"(?<![A-Za-z0-9_]){name}{REPAIR_SEP}{MARKER}{SEP}(?:是|應該是)?{SEP}({name})(?![A-Za-z0-9_])", repair_name, "name_repair")

    # A whole-clause restart must explicitly retract the earlier clause and
    # restart with the same subject/opening, rather than merely criticize it.
    # A semicolon closes a separate request. Never include that earlier
    # request in the retracted clause merely because both start with 我們.
    restart = rf"(^|[。！？；;\n])(?P<old>[^，,。！？；;\n]{{2,100}})[，,]{SEP}{MARKER}[，,]{SEP}(?P<new>[^，,。！？；;\n]{{2,100}})"
    def repair_clause(m):
        old, new = m['old'].strip(), m['new'].strip()
        # A repeated subject alone does not retract an earlier constraint or
        # completed fact. Additive restarts (also / still / additionally) must
        # not erase the preceding statement, even in a long correction chain.
        if (re.search(r'[不沒未別勿無]|禁止|如果|除非|只要|只有|雖然|假如|要是|已經|曾經|昨天|去年|剛才|[0-9零〇一二兩三四五六七八九十百千萬億]', old)
                or re.match(r'(?:我們|你們|他們|她們|我|你|他|她)?(?:也|還|另外|同樣|更要|再加)', new)):
            return m[0]
        common = 0
        for a, b in zip(old, new):
            if a != b: break
            common += 1
        if common < 2 or not re.match(r"(?:我|我們|你|你們|他|他們|她|她們|請|先|明天|今天|這次)", new):
            return m[0]
        return m[1] + new
    replace(restart, repair_clause, "clause_restart")

    # ASR may omit both commas around an explicit retraction. Only discard a
    # short object when the entire task opening is repeated verbatim. Keeping
    # the replacement outside the match lets a chain converge one repair at a
    # time without swallowing later clauses or relying on generated punctuation.
    task = (r"(?:我想(?:要)?(?:先)?|我們先|請幫我|這次先)"
            r"(?:規劃|整理|製作|設計|準備|安排|開啟|使用|打開|做)")
    # A character-count limit cannot prove this is only an object: "資料並保留
    # 原檔" is short but carries another obligation. Use a closed noun grammar;
    # modifiers/recipients/conditions wait for a separate, evidenced repair.
    task_object = r"(?:海報|簡報|文案|資料|需求|網站|影片|圖示|介面|表格|文件|文章|訪談|會議|郵件|報告|原型|封面|名單)"
    explicit_retraction = rf"(?:[啊喔哦欸]{SEP}(?:不是|不對)|我說錯了|更正一下)"
    # ASR can leave an entire paragraph unpunctuated. The explicit connective
    # is also a boundary, but must stay outside the replaced task so earlier
    # requests, amounts and conditions survive repeated repairs.
    task_restart = (rf"(^|[，,。！？\n]|(?<=然後))(?P<link>然後|所以|另外|還有|那)?"
                    rf"(?P<stem>{task})(?P<wrong>{task_object}){SEP}"
                    rf"{explicit_retraction}{SEP}(?P=stem)(?=[\u3400-\u9fff])")
    def repair_task(m):
        if re.match(r'(?:也|還|不|沒|未|只|另外|同樣)', text[m.end():]):
            return m[0]
        return m[1] + (m['link'] or '') + m['stem']
    replace(task_restart, repair_task, "unpunctuated_task_restart")

    # "...文字，不是文字，我們原本...功能" explicitly repeats the
    # rejected word and restarts the same task. Require the entire task stem
    # to reappear; a mere common subject is not sufficient to discard facts.
    repeated_word = (r"(^|[，,。！？\n])(?P<link>然後|所以|另外|還有|那)?(?P<stem>(?:我們|我|請|這次|先)[^，,。！？\n]{2,45}?)"
                     r"(?P<wrong>[\u3400-\u9fff]{2,4})[，,、 \t]*不是[，,、 \t]*(?P=wrong)"
                     r"[，,、 \t]*(?P<new>[^，,。！？\n]{4,100})")
    def repair_repeated_word(m):
        stem, wrong, new = m['stem'], m['wrong'], m['new']
        anchor = stem.replace('可能', '').replace('那一些', '那些')
        unsafe = r"[0-9零〇一二兩三四五六七八九十百千萬億不沒未無別勿]|喜歡|討厭|支持|反對|生氣|擔心"
        if (len(anchor) < 4 or not new.startswith(anchor) or
                not re.search(r'規劃|整理|製作|做|設計|準備|安排|開啟|使用|打開', stem) or
                re.search(unsafe, stem.replace('那一些', '那些') + wrong) or
                len(new) < len(anchor) + 2 or new[len(anchor):].startswith(wrong)):
            return m[0]
        return m[1] + (m['link'] or '') + new
    replace(repeated_word, repair_repeated_word, "repeated_word_restart")

    # Nelsen's daily-input preference: a value followed by its explicitly
    # rejected alternative is rendered once. Restrict this to a named numeric
    # slot and a complete negated value, never general '不是' statements.
    slot = r"(?:預算|費用|金額|價格|報價|總價|人數|數量)"
    forward = rf"(?P<prefix>{slot}(?:是|為|用|只有)?\s*)(?P<good>{NUMBER})\s*(?P<unit1>{UNIT})?{SEP}不是{SEP}(?P<bad>{NUMBER})\s*(?P<unit2>{UNIT})?(?=$|[，,。！？；;\n]|我|你|他|她|先|再|但|而且)"
    def keep_value(m):
        a, b = m['unit1'], m['unit2']
        if not _same_unit(a, b): return m[0]
        good_is_last = m.start('good') > m.start('bad')
        # "不是500元，是50元也不夠" rejects both amounts; a later value
        # qualified as another charge ("才是運費") is not the replacement
        # for this slot either. Match the same restraint as explicit repairs
        # above before discarding the first amount and its negation.
        if good_is_last and (_qualifies_another_role(text[m.end():]) or re.match(r"\s*(?:也|都|同樣|不|沒|未|太|很|是|[才纔]是|的)", text[m.end():])):
            return m[0]
        if good_is_last and not b and re.match(r"[A-Za-z0-9\u3400-\u9fff]", text[m.end():].lstrip()):
            return m[0]
        unit = (b or a) if good_is_last else (a or b)
        return m['prefix'] + m['good'] + (unit or '')
    replace(forward, keep_value, "rejected_numeric_alternative")
    reverse = rf"(?P<prefix>{slot}){SEP}不是{SEP}(?P<bad>{NUMBER})\s*(?P<unit1>{UNIT})?{SEP}(?:而)?是{SEP}(?P<good>{NUMBER})\s*(?P<unit2>{UNIT})?"
    replace(reverse, keep_value, "corrected_numeric_alternative")

    # Remove false starts, not emphatic reduplication such as 慢慢 / 非常非常.
    replace(r"(^|[，,。！？\n])((?:我想|我們先|我覺得|我打算|請幫我|我希望))\s*(?:[，,]\s*)?\2", r"\1\2", "false_start")
    replace(r"(^|[，,。！？\n])(我|你|他|她)(?:[，,]?\2)+(?=想|要|覺得|打算|希望|會|可以)", r"\1\2", "stutter")
    replace(r"(^|[，,。！？\n])([^，,。！？\n]{4,80})[，,]\s*\2(?=[，,。！？\n]|$)",
            lambda m: m[0] if re.search(r"[不沒未別勿無]|真的|非常|一定|務必", m[2]) else m[1]+m[2], "repeated_clause")
    return text


# 口語贅詞：只拿掉聽得出來是停頓或口吃的部分，不碰語氣與用字。
# 「慢慢」「看看」「非常非常」是正常的疊字或強調，不是口吃；
# 只收斂可辨識的單字起頭或連接詞重複。不能只靠次數判斷：
# 分機「一一一三」和拒絕「不，不，不」都不能少字。
# 「下週二，啊不是，下週三」：日期與星期的改口，留最後說的那個。
WEEKDAY = r"(?:(?:下下|下|這|上|本)?(?:週|星期|禮拜)[一二三四五六日天末](?![一二三四五六日天])|(?:這|下|上)?個?(?:月|週|星期|禮拜)(?:初|底|末)(?![一二三四五六日天])|(?:這|下|上)個(?:月|週|星期|禮拜)(?![一二三四五六日天末初底])|(?:今|明|後|昨|前)天|大後天|大前天|(?:今|明|去|前)年)"
# Qualifiers are checked in the callback with whitespace and preceding
# negation, so this broader date pass cannot undo _segment's protection.
# Match the complete adjacent chain before checking its final qualifier.
# Pairwise substitution leaves intermediate dates behind and can discard
# part of a rejection before seeing that the final date is also rejected.
# In a repeated capture, group 2 is the last date.
WEEKDAY_REPAIR = re.compile(r"(" + WEEKDAY + r")(?:" + SEP + MARKER + SEP + r"(" + WEEKDAY + r"))+")
LEADING_FILLER = re.compile(r"(^|[。！？!?\n])([ \t]*)(?:[嗯呃]+|[啊喔哦欸]+(?=[，,、 \t]))[，,、 \t]*")
STUTTER_SINGLE = re.compile(r"([我你妳他她它對对])(?:[，,、 \t]*\1){2,}")
STUTTER_WORDS = ("然後", "就是", "因為", "所以", "但是", "不過", "而且", "還有", "其實", "如果", "可以", "可能", "應該",
                 "那個", "這個", "那種", "這種", "這樣", "那樣", "這邊", "那邊", "我們", "你們", "他們", "大家",
                 "就是說", "也就是", "所謂", "比如說", "譬如說", "例如", "反正", "當然", "基本上", "我覺得", "我想")
STUTTER_WORD = re.compile("(" + "|".join(sorted(map(re.escape, STUTTER_WORDS), key=len, reverse=True)) + r")(?:[，,、 \t]*\1)+")


def _fillers(text, edits):
    def weekday(m):
        prefix = re.split(r'[，,。！？\n]', text[:m.start()])[-1]
        tail = text[m.end():]
        if (re.search(r'[不沒未別勿無]|禁止', prefix) or
                _qualifies_another_role(tail) or
                re.match(r'\s*(?:也|都|同樣|不|沒|未|別|勿|無|是|[才纔]|就|只|隻|僅|還|的)', tail)):
            return m[0]
        edits.append({"kind": "repair", "removed": m[0], "kept": m[2]})
        return m[2]
    text = WEEKDAY_REPAIR.sub(weekday, text)
    def leading(m):
        edits.append({"kind": "filler", "removed": m[0][len(m[1]) + len(m[2]):].strip("，,、 \t")})
        return m[1] + m[2]
    text = LEADING_FILLER.sub(leading, text)
    def single(m):
        edits.append({"kind": "stutter", "removed": m[0], "kept": m[1]})
        return m[1]
    text = STUTTER_SINGLE.sub(single, text)
    def word(m):
        edits.append({"kind": "stutter", "removed": m[0], "kept": m[1]})
        return m[1]
    text = STUTTER_WORD.sub(word, text)
    return text


def clean_spoken_text(text):
    edits = []
    parts, start = [], 0
    for left, right in protected_spans(text) + [(len(text), len(text))]:
        segment = text[start:left]
        # A chain of corrections can contain more than one final revision.
        # Each accepted edit shortens a segment (punctuation is length-neutral).
        # Converge even for long correction chains; never stop half-repaired.
        for _ in range(len(segment) + 1):
            revised = _segment(segment, edits)
            if revised == segment: break
            segment = revised
        segment = _fillers(segment, edits)
        parts.extend((segment, text[left:right]))
        start = right
    return ''.join(parts), edits
