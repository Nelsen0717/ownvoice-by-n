"""預設整理：只拿掉口語贅詞，不改、不加任何字。

只刪白名單裡的詞。引述（「」『』“”）、反引號程式碼、網址整段不動。
回傳的 edits 跟 spoken_cleanup 同格式：[{"kind": ..., "count": n}]。

白名單與規則：
1. 句首或標點（，。！？換行）後面的停頓贅詞，後面緊接停頓的逗號或空白才拿掉：
   就是說、就是、那個、這個、欸、呃、嗯、額。連同它後面那個逗號一起拿。
   「然後呢，」只拿掉「呢」變成「然後，」。「你看，」「其實」「我覺得」「對吧」「然後」不是贅詞。
2. 句尾語助詞 啊、啦、喔 緊接在 ，。！？ 前面時拿掉；前一個字是
   好、對、是、行、不、要、有、沒 的保留（「好啊。」「對啊，」），「呢」不動（問句）。
3. 同一個贅詞連講兩次（就是就是、那個那個、這個這個）先合併成一次，再套規則 1。
"""
import re

from spoken_cleanup import protected_spans

_BOUNDARY = r"(?P<b>(?:^|[，,。！？!?\n]))"
_COMMA = r"[ \t]*[，,、]"
# 有逗號停頓就算；只有空白時，後面若緊接英數字（那個 Grok Bot、這個 API），
# 那是在修飾名稱，不是停頓。
_PAUSE_AFTER_PURE = rf"(?:{_COMMA}|[ \t]+)"
_PAUSE_AFTER_WORD = rf"(?:{_COMMA}|[ \t]+(?![A-Za-z0-9]))"

# 規則 1：純停頓聲（嗯呃額欸）。
_PURE = re.compile(rf"{_BOUNDARY}[ \t]*(?:嗯+|呃+|額+|欸+){_PAUSE_AFTER_PURE}")
# 規則 1：可能有實義的詞（就是說、就是、那個、這個）。
# 「那個，還是那個」這類在挑選的句子不動。
_WORD = re.compile(rf"{_BOUNDARY}[ \t]*(?:就是說|就是|那個|這個){_PAUSE_AFTER_WORD}(?!還是|或是|或者)")
# 「就是」後面沒有逗號、直接接 在／從／想說／我想／我覺得／我們想，是口述常見的起頭贅詞
# （「，就是在那個 Marketplace」）。範圍刻意很小，其他情況沒有停頓就不動。
_JUST_BEFORE = re.compile(rf"{_BOUNDARY}[ \t]*就是(?=在|從|想說|我想|我覺得|我們想)")
# 規則 1 特例：「然後呢，」是語氣，不是問句。
_THEN_NE = re.compile(rf"{_BOUNDARY}(?P<w>然後)呢(?=[ \t]*[，,])")

# 規則 3：連續兩次以上。
_REPEAT_ADJACENT = re.compile(r"(就是說|就是|那個|這個)(?:[ \t]*\1)+")
_REPEAT_AT_CLAUSE = re.compile(rf"{_BOUNDARY}[ \t]*(?P<w>就是說|就是|那個|這個)(?:[ \t]*[，,、][ \t]*(?P=w))+")

# 規則 2：句尾語助詞。前一個字必須是中文字，且不是 好對是行不要有沒。
_PARTICLE = re.compile(r"(?<=[㐀-鿿])(?<![好對是行不要有沒])[啊啦喔]+(?=[，。！？])")


def _sub(pattern, repl, text, kind, edits):
    count = 0

    def replace(match):
        nonlocal count
        count += 1
        return repl(match)

    text = pattern.sub(replace, text)
    if count:
        edits.append({"kind": kind, "count": count})
    return text


def _clean_segment(segment, edits):
    # 規則 3 先合併，再套規則 1。逗號隔開的重複只在子句開頭處理，避免
    # 吃掉「這個，這個，還有這個」這種逐項指認。
    segment = _sub(_REPEAT_AT_CLAUSE, lambda m: m["b"] + m["w"], segment, "filler_repeat", edits)
    segment = _sub(_REPEAT_ADJACENT, lambda m: m[1], segment, "filler_repeat", edits)
    # 刪掉一個贅詞後，後面可能又露出下一個（就是，那個，我們），所以重複到穩定。
    for _ in range(8):
        before = segment
        segment = _sub(_PURE, lambda m: m["b"], segment, "filler", edits)
        segment = _sub(_WORD, lambda m: m["b"], segment, "filler", edits)
        segment = _sub(_JUST_BEFORE, lambda m: m["b"], segment, "filler", edits)
        if segment == before:
            break
    segment = _sub(_THEN_NE, lambda m: m["b"] + m["w"], segment, "filler", edits)
    segment = _sub(_PARTICLE, lambda m: "", segment, "sentence_particle", edits)
    return segment


def _merge(edits):
    merged = {}
    for edit in edits:
        merged[edit["kind"]] = merged.get(edit["kind"], 0) + edit["count"]
    return [{"kind": kind, "count": count} for kind, count in merged.items()]


def merge_edits(*groups):
    """把幾份 edits 合在一起：同一種 kind 只有 count 的加總，其餘照原樣保留。"""
    counted, others = {}, []
    for group in groups:
        for edit in group or []:
            if set(edit) == {"kind", "count"}:
                counted[edit["kind"]] = counted.get(edit["kind"], 0) + edit["count"]
            else:
                others.append(edit)
    return [{"kind": kind, "count": count} for kind, count in counted.items()] + others


def remove_fillers(text):
    """回傳 (拿掉贅詞後的文字, edits)。只刪不改；引述、程式碼、網址原樣保留。"""
    edits, parts, start = [], [], 0
    for left, right in protected_spans(text) + [(len(text), len(text))]:
        segment = text[start:left]
        # 保護區之後的片段開頭不是句首：加一個不是標點的哨兵字元，處理完再拿掉。
        sentinel = "\x00" if start > 0 else ""
        cleaned = _clean_segment(sentinel + segment, edits)
        parts.extend((cleaned[len(sentinel):], text[left:right]))
        start = right
    return "".join(parts), _merge(edits)
