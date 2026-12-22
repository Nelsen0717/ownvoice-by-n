"""會後記錄頁的改字提議、口語改字句型、這一場出現的英文詞（2026-11-28）。全部只讀逐字稿，提議要使用者確認才會改。

suggest-fixes <場次>
  「你的詞」＝資料目錄 meeting-terms.json 的 terms＋這一場的 terms.txt＋個人字庫（vocabulary.local.json）裡的名稱，三個都只讀。
  逐字稿裡出現、但不是「你的詞」的寫法，跟某個你的詞：
  - 漢字：一字一字比讀音（macOS 內建的讀音服務，跟 meeting_terms 同一套；多音字照系統給的）。
      same＝注音完全一樣（含聲調）；near＝只差聲調，或差在台灣人常混的音（ㄣ／ㄥ、ㄓㄔㄕ／ㄗㄘㄙ、ㄋ／ㄌ、ㄖ／ㄌ；ㄈ／ㄏ 實測誤報太多拿掉了）。
  - 英文：不分大小寫比拼法。只差空白、連字號或大小寫；短詞（4 個字母以內）同長度差一個字母；
      長詞差一到兩個字母（from 是英文字典裡的字時只准差一個）。英文的一律是 near。
  擋法（寧可少提）：from 本身是你的詞不提；系統斷詞認得的一般中文詞（例如「城市」）要出現 3 次以上才提、而且只提 same；
  英文字典裡的字要出現 3 次以上；其他英文寫法要出現 2 次以上；按過「不要再提」的不提（這一場的、以後每一場的）。
  結果存在場次資料夾的 suggest-fixes.json（逐字稿、你的詞、不要再提的清單變了才重算）。
dismiss-fix <場次> [--always] -- <A> <B>：這一場不再提（寫在 suggest-fixes.json）；--always 寫進 meeting-terms.json 的 not。
spot-words <場次>：這一場出現的英文詞與次數，扣掉你的詞、英文字典裡有的字、常見縮寫（AI、API、B2B…）與只出現一次的，照次數排，最多 30 個。
parse-fix -- <一句話>：固定句型（把 X（都／全部）改成／換成／改為 Y；X 改成 Y；X → Y；一句可以好幾組），不叫模型。
"""
import hashlib
import json
import re
import unicodedata
from functools import lru_cache
from pathlib import Path

import meeting
import meeting_review
import meeting_vocab
import readings

CACHE = "suggest-fixes.json"
VERSION = "1"
MAX_SUGGESTIONS = 30
COMMON_WORD_MIN = 5   # 常見英文單字當成誤寫要出現的最少次數（2026-11-28 五場實測：五場裡沒有一條單字型的對提議）
MAX_SPOT = 30
ROOT = Path(__file__).resolve().parent.parent
_HAN = re.compile(r"[一-鿿]+")
_EN = re.compile(r"[A-Za-z][A-Za-z0-9]*(?:[.'\-][A-Za-z0-9]+)*")


class SuggestError(meeting_review.ReviewError):
    pass


# ---------------------------------------------------------------- 你的詞

def your_words(folder, data_dir):
    words = []
    doc, _ = meeting_vocab.loose_doc(data_dir)
    for t in (doc or {}).get("terms") or []:
        text = t if isinstance(t, str) else (t.get("text") if isinstance(t, dict) else None)
        if isinstance(text, str) and text.strip():
            words.append(text.strip())
    words += meeting.read_terms(folder)
    try:
        import vocabulary
        words += [t for t in vocabulary.personal_terms(ROOT, Path(data_dir)) if isinstance(t, str) and t.strip()]
    except Exception:   # 個人字庫讀不到就只用前兩個
        pass
    return list(dict.fromkeys(w.strip() for w in words if 0 < len(w.strip()) <= 40)), meeting_vocab.not_pairs(doc)


def _en_key(text):
    return re.sub(r"[^0-9a-z]", "", text.casefold())


# ---------------------------------------------------------------- 讀音

@lru_cache(maxsize=1)
def _syllable_reader():
    loaded = readings._foundation()
    if not loaded:
        return None
    import ctypes
    cf, mandarin, _strip, _ = loaded

    def read(word):
        data = word.encode("utf-16-le")
        base = cf.CFStringCreateWithCharacters(None, data, len(data) // 2)
        if not base:
            return None
        mutable = cf.CFStringCreateMutableCopy(None, 0, base)
        cf.CFRelease(base)
        if not mutable:
            return None
        try:
            if not cf.CFStringTransform(mutable, None, mandarin, False):
                return None
            length = cf.CFStringGetLength(mutable)
            buffer = ctypes.create_string_buffer(length * 2 + 2)
            cf.CFStringGetCharacters(mutable, readings._CFRange(0, length), buffer)
            return buffer.raw[:length * 2].decode("utf-16-le")
        finally:
            cf.CFRelease(mutable)
    return read


TONE_MARK = {"̄": 1, "́": 2, "̌": 3, "̀": 4}
INITIALS = ("zh", "ch", "sh", "b", "p", "m", "f", "d", "t", "n", "l", "g", "k", "h", "j", "q", "x", "r", "z", "c", "s")
Y_W = {"yi": "i", "ya": "ia", "ye": "ie", "yao": "iao", "you": "iou", "yan": "ian", "yin": "in", "yang": "iang", "ying": "ing",
       "yong": "iong", "yu": "v", "yue": "ve", "yuan": "van", "yun": "vn", "yo": "io",
       "wu": "u", "wa": "ua", "wo": "uo", "wai": "uai", "wei": "uei", "wan": "uan", "wen": "uen", "wang": "uang", "weng": "ueng"}


def _syllable(raw):
    """帶聲調的拼音一個音節 → (聲母, 韻母, 聲調)；韻母照注音的寫法（iou、uei、uen 展開，ü 寫成 v）。"""
    decomposed = unicodedata.normalize("NFD", raw.casefold())
    tone = 5
    letters = []
    for ch in decomposed:
        if ch in TONE_MARK:
            tone = TONE_MARK[ch]
        elif ch == "̈":
            letters[-1:] = ["v"]
        elif "a" <= ch <= "z":
            letters.append(ch)
        else:
            return None
    s = "".join(letters)
    if not s:
        return None
    if s in Y_W:
        return "", Y_W[s], tone
    initial = next((i for i in INITIALS if s.startswith(i) and len(s) > len(i)), "")
    final = s[len(initial):]
    if not initial and s[0] in "yw":
        return None
    if initial in ("j", "q", "x") and final.startswith("u"):
        final = "v" + final[1:]
    final = {"iu": "iou", "ui": "uei", "un": "uen"}.get(final, final)
    return initial, final, tone


def _near_key(syl):
    """台灣常混的音併成同一個：ㄓㄔㄕ→ㄗㄘㄙ、ㄋ／ㄖ→ㄌ、ㄥ→ㄣ。不含聲調。"""
    initial, final, _ = syl
    # ㄈ／ㄏ 本來也算，五場實測只抓到兩條錯的（環中→房仲、又混→有風）、沒有一條對的，拿掉（2026-11-28）
    initial = {"zh": "z", "ch": "c", "sh": "s", "n": "l", "r": "l"}.get(initial, initial)
    final = re.sub(r"ng$", "n", final)
    final = {"on": "uen", "ion": "vn", "uen": "uen"}.get(final, final)
    return initial, final


@lru_cache(maxsize=20000)
def toned(word):
    """一個漢字詞 → 每個字的 (聲母, 韻母, 聲調)；讀不到就 None。"""
    if not _HAN.fullmatch(word or ""):
        return None
    read = _syllable_reader()
    if read is None:
        return None
    text = read(word)
    parts = (text or "").split()
    if len(parts) != len(word):
        return None
    out = tuple(_syllable(p) for p in parts)
    return None if any(x is None for x in out) else out


def compare(source, target):
    """'same'／'near'／None。"""
    a, b = toned(source), toned(target)
    if a is None or b is None or len(a) != len(b):
        return None
    if a == b:
        return "same"
    if all(_near_key(x) == _near_key(y) for x, y in zip(a, b)):
        return "near"
    return None


# ---------------------------------------------------------------- 英文

COMMON_EN = set("""a about after again all also am an and any are as at back be because been before being best big but by
can come could day did do does done down each even every first for from get give go going good got great had has have he her
here him his how i if in into is it its just know last let like little long look made make man many may me more most much must
my new next no not now of off oh ok okay old on one only or other our out over own people please really right said same say see
she should show so some still such take than thank thanks that the their them then there these they thing think this those
time to too two up us use very want was way we well were what when where which while who why will with work would yeah yes
yet you your test demo data model app web code mail email file files page user users team plan line link list note notes
online system video photo phone call meeting meetings google apple line facebook instagram threads youtube
ai api gpt chatgpt b2b b2c ui ux pm kpi okr crm sop ig fb ceo cto coo cxo url pdf seo app ios mac pc ppt excel""".split())


@lru_cache(maxsize=1)
def _dictionary():
    try:
        return {w.strip().casefold() for w in Path("/usr/share/dict/words").read_text(encoding="utf-8", errors="ignore").split()}
    except OSError:
        return set()


def is_english_word(text):
    key = text.casefold()
    if key in COMMON_EN or key in _dictionary():
        return True
    for tail, back in (("ies", "y"), ("es", ""), ("s", ""), ("ed", ""), ("ed", "e"), ("ing", ""), ("ing", "e")):
        if key.endswith(tail) and len(key) - len(tail) >= 4 and key[:-len(tail)] + back in _dictionary():
            return True
    return False


def _distance(a, b, limit=2):
    """編輯距離（相鄰兩字對調算一次）；超過 limit 就回 limit+1。"""
    if abs(len(a) - len(b)) > limit:
        return limit + 1
    prev2, prev = None, list(range(len(b) + 1))
    for i in range(1, len(a) + 1):
        cur = [i] + [0] * len(b)
        for j in range(1, len(b) + 1):
            cost = 0 if a[i - 1] == b[j - 1] else 1
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            if prev2 is not None and i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]:
                cur[j] = min(cur[j], prev2[j - 2] + 1)
        if min(cur) > limit:
            return limit + 1
        prev2, prev = prev, cur
    return prev[-1]


def english_match(source, word):
    """(差幾個字母, 說明) 或 None。0＝只差空白、連字號、大小寫。"""
    ks, kw = _en_key(source), _en_key(word)
    if not ks or not kw or source == word:
        return None
    if ks == kw:
        if source.casefold() == word.casefold() and is_english_word(source):
            return None   # 只差大小寫的一般英文字（scale／SCALE）：大多是本來就在講那個字
        return 0, f"寫法跟你的詞「{word}」只差空白或大小寫"
    if len(kw) <= 2 or (kw in ks and len(ks) > len(kw)):
        return None   # 兩個字母的詞太容易撞；「by Acme」「Acme.AI」這種是你的詞再加別的字
    if len(kw) <= 4:
        if is_english_word(source) or len(ks) != len(kw) or sum(x != y for x, y in zip(ks, kw)) != 1:
            return None
        return 1, f"拼法跟你的詞「{word}」只差一個字母"
    limit = 1 if is_english_word(source) else 2
    d = _distance(ks, kw, limit)
    if d > limit:
        return None
    return d, f"拼法跟你的詞「{word}」只差{'一' if d == 1 else '兩'}個字母"


def _en_spans(text, max_tokens=3):
    """英文詞（連著、中間只隔一個空白的最多三個）：[(起點, 終點, 原文)]。"""
    toks = list(_EN.finditer(text))
    out = []
    for i in range(len(toks)):
        for n in range(1, max_tokens + 1):
            if i + n > len(toks):
                break
            if n > 1 and text[toks[i + n - 2].end():toks[i + n - 1].start()] != " ":
                break
            out.append((toks[i].start(), toks[i + n - 1].end(), text[toks[i].start():toks[i + n - 1].end()]))
    return out


# ---------------------------------------------------------------- 提議

def _texts(transcript):
    return [s.get("text") or "" for s in (transcript or {}).get("segments") or [] if isinstance(s, dict) and not s.get("failed")]


def compute(texts, words, not_pairs=frozenset()):
    """逐字稿每一句的文字、你的詞 → 提議清單（不看快取、不寫檔）。"""
    own = set(words)
    own_en = {_en_key(w) for w in words if w.isascii()}
    best = {}   # from → (排序鍵, 提議)

    def offer(source, target, count, confidence, why, rank):
        if source in own or (source, target) in not_pairs:
            return
        row = {"from": source, "to": target, "count": count, "confidence": confidence, "why": why}
        key = (0 if confidence == "same" else 1, -count, rank)
        if source not in best or key < best[source][0]:
            best[source] = (key, row)

    # 漢字：跟每個你的詞同樣長度的片段一個一個比讀音（先用單字讀音篩，再整個詞讀一次確認）
    han_words = [w for w in words if _HAN.fullmatch(w) and 2 <= len(w) <= 8 and toned(w)]
    if han_words:
        counts = {}
        for text in texts:
            edges = readings.word_boundaries(text)   # 片段的頭尾要落在系統斷詞的邊界上（擋掉「這樣可以」裡的「樣可」）
            for run in _HAN.finditer(text):
                s, base = run.group(), run.start()
                for w in han_words:
                    n = len(w)
                    for i in range(len(s) - n + 1):
                        piece = s[i:i + n]
                        if piece == w or (edges is not None and (base + i not in edges or base + i + n not in edges)):
                            continue
                        counts[(piece, w)] = counts.get((piece, w), 0) + 1
        char_key = {}

        def ck(ch):
            if ch not in char_key:
                t = toned(ch)
                char_key[ch] = _near_key(t[0]) if t else None
            return char_key[ch]
        for (piece, w), count in counts.items():
            if any(ck(a) is None or ck(a) != ck(b) for a, b in zip(piece, w)):
                continue
            how = compare(piece, w)
            if how is None:
                continue
            known = readings.is_word(piece)
            if known and (how != "same" or count < 3):
                continue   # 一般詞（城市、成交）：只在同音而且出現 3 次以上才提
            why = f"唸起來跟你的詞「{w}」一樣" if how == "same" else f"唸起來跟你的詞「{w}」很像"
            offer(piece, w, count, how, why, 0)

    # 英文：拼法
    en_words = [w for w in words if w.isascii() and _en_key(w)]
    if en_words:
        counts = {}
        inside = {}   # 單一英文字出現在「本身就像你某個詞」的較長片段裡的次數（cloud code 裡的 code）
        match_cache = {}

        def matches_any(span):
            if span not in match_cache:
                match_cache[span] = span in own or any(english_match(span, w) is not None for w in en_words)
            return match_cache[span]
        for text in texts:
            spans = _en_spans(text)
            for start, end, span in spans:
                counts[span] = counts.get(span, 0) + 1
                if " " in span:
                    continue
                if any(s <= start and end <= e and (s, e) != (start, end) and matches_any(t) for s, e, t in spans):
                    inside[span] = inside.get(span, 0) + 1
        for span, count in counts.items():
            if _en_key(span) in own_en and span in own:
                continue
            for w in en_words:
                m = english_match(span, w)
                if m is None:
                    continue
                d, why = m
                if d > 0 and _en_key(span) in own_en:
                    continue   # 這個寫法本身是另一個你的詞
                dictionary = is_english_word(span) or all(is_english_word(t) for t in span.split())
                if count < (3 if dictionary else 2) and d > 0:
                    continue
                if d > 0 and " " not in span and is_english_word(span):
                    # 常見英文單字（code → Codex）：至少 COMMON_WORD_MIN 次，而且大多數是單獨出現、不是別的詞的一部分
                    alone = count - inside.get(span, 0)
                    if count < COMMON_WORD_MIN or alone * 2 <= count:
                        continue
                if d == 0 and count < 1:
                    continue
                offer(span, w, count, "near", why, d)
    rows = [row for _, row in sorted(best.values(), key=lambda kv: kv[0])]
    return rows[:MAX_SUGGESTIONS]


def _state(folder):
    data = meeting.read_json(Path(folder) / CACHE, {}) or {}
    return data if isinstance(data, dict) else {}


def _dismissed(state):
    return {(r["from"], r["to"]) for r in state.get("dismissed") or [] if isinstance(r, dict) and isinstance(r.get("from"), str) and isinstance(r.get("to"), str)}


def _session_dismissed(folder):
    """這一場按過「這個不用改」的（存在 notes.json 的 fix_dismissed，跟著 undo 走）＋舊的快取檔裡記的。"""
    notes = meeting.read_json(Path(folder) / "notes.json", {}) or {}
    rows = notes.get("fix_dismissed") if isinstance(notes, dict) else None
    return _dismissed({"dismissed": rows if isinstance(rows, list) else []}) | _dismissed(_state(folder))


def suggest_fixes(folder, data_dir):
    folder = meeting_review.require_session(folder)
    transcript = meeting.read_json(folder / "transcript.json")
    if not isinstance(transcript, dict):
        raise SuggestError("這場還沒有逐字稿")
    words, never = your_words(folder, data_dir)
    state = _state(folder)
    dismissed = _session_dismissed(folder)
    raw = (folder / "transcript.json").read_bytes()
    key = hashlib.sha1(json.dumps([VERSION, hashlib.sha1(raw).hexdigest(), words, sorted(never), sorted(dismissed)],
                                  ensure_ascii=False).encode()).hexdigest()[:16]
    if state.get("key") == key and isinstance(state.get("suggestions"), list):
        return {"suggestions": state["suggestions"]}
    rows = compute(_texts(transcript), words, never | dismissed)
    _save(folder, {**state, "key": key, "suggestions": rows})
    return {"suggestions": rows}


def _save(folder, state):
    try:
        meeting.write_json(Path(folder) / CACHE, state)
    except OSError:   # 存不了快取不影響提議
        pass


def dismiss_fix(folder, source, target, always=False, data_dir=None):
    """這條提議這一場不用改（記在 notes.json 的 fix_dismissed）；always：以後每一場都不要提（meeting-terms.json 的 not）。
    走 _action：可以 undo（always 那一筆也一起退）。"""
    folder = meeting_review.require_session(folder)
    source = meeting_vocab.check_word(source, "原本的字")
    target = meeting_vocab.check_word(target, "要改成的字")
    if always and data_dir is not None:
        doc, problem = meeting_vocab.loose_doc(data_dir)
        if doc is None:
            raise meeting_vocab.TermsFileError(problem)
    with meeting_review._action(folder, "dismiss_fix", data_dir, touches_terms=bool(always)):
        notes = meeting.read_json(folder / "notes.json")
        if not isinstance(notes, dict):
            raise SuggestError("這場的記錄讀不懂，請先重新整理這一場")
        rows = [r for r in notes.get("fix_dismissed") or [] if isinstance(r, dict)]
        if (source, target) not in _dismissed({"dismissed": rows}):
            rows.append({"from": source, "to": target})
        notes["fix_dismissed"] = rows
        meeting.write_json(folder / "notes.json", notes)
        if always:
            meeting_vocab.edit(data_dir, lambda doc: meeting_vocab.add_not(doc, source, target))
    return {"dismissed": {"from": source, "to": target}, "always": bool(always)}


def spot_words(folder, data_dir):
    folder = meeting_review.require_session(folder)
    transcript = meeting.read_json(folder / "transcript.json")
    if not isinstance(transcript, dict):
        raise SuggestError("這場還沒有逐字稿")
    words, _ = your_words(folder, data_dir)
    own = {_en_key(w) for w in words if w.isascii()} | {_en_key(t) for w in words if w.isascii() for t in w.split()}
    counts, shown = {}, {}
    for text in _texts(transcript):
        for m in _EN.finditer(text):
            token = m.group()
            key = _en_key(token)
            if len(key) < 2 or key.isdigit() or key in own or token.casefold() in COMMON_EN:
                continue
            counts[key] = counts.get(key, 0) + 1
            shown.setdefault(key, {})
            shown[key][token] = shown[key].get(token, 0) + 1
    rows = []
    for key, count in counts.items():
        text = max(shown[key].items(), key=lambda kv: kv[1])[0]   # 最常見的寫法；一樣多取先出現的
        if count < 2 or is_english_word(text):
            continue   # 只出現一次的、英文字典裡有的字（Project、Cloud）不列：要的是一眼看得出來的怪寫法
        rows.append({"text": text, "count": count})
    rows.sort(key=lambda r: (-r["count"], r["text"].casefold()))
    return {"words": rows[:MAX_SPOT]}


# ---------------------------------------------------------------- 口語改字

# 2026-11-28 驗收第 11 條收緊：一句話先照標點與「然後、還有、以及、另外」切成小句，每一小句「整句」都要是改字句型，
# 扣掉句型的字之後不能還剩別的（「今天我們要把這個問題改成明天處理」「我覺得這樣改成本會增加」都不算）。
# X、Y 各不超過 20 個字；X 不能含明顯的句子成分（人稱、時間、「覺得」「這個」…）；中間的空白照留（Acme Bot、a b → c d）。
_CLAUSE = re.compile(r"[，,。；;、！？!?\n]+|(?:然後|還有|以及|另外)")
_Q = r"[「」『』\"'“”‘’]?"
_LEAD = r"(?:(?:請|麻煩你?|幫我|可以|我想|我要|要|再|跟|和)\s*)*"
_VERB = r"(?:改成|換成|改為|換為|改做|寫成)"
_ALL = r"(?:都|全部|通通|全都)?"
_TAIL = r"(?:吧|喔|哦|好了|就好|一下|嗎|呢|啦)?"
_WORD = r"(?P<{}>[^「」『』\"'“”‘’→]{{1,40}}?)"
_PAIR = re.compile(r"^" + _LEAD + r"(?:把|將)?\s*" + _Q + _WORD.format("a") + _Q + r"\s*" + _ALL + r"\s*" + _VERB + r"\s*"
                   + _Q + _WORD.format("b") + _Q + r"\s*" + _TAIL + r"$")
_ARROW = re.compile(r"^" + _Q + _WORD.format("a") + _Q + r"\s*(?:→|->|=>)\s*" + _Q + _WORD.format("b") + _Q + r"$")
MAX_FIX_WORD = 20
_NOT_A_WORD = re.compile(r"我們|你們|他們|大家|今天|明天|昨天|下週|上週|覺得|因為|所以|如果|這個|那個|這樣|那樣|什麼|問題|^我|^你|要把|把|說|要$")


def parse_fix(text):
    """「把會圓都改成會員，訪課改成訪客」→ 兩組（錯的、對的）。只認固定句型，不叫模型；認不出來回空的。"""
    text = (text or "").strip()
    pairs = []
    for clause in _CLAUSE.split(text):
        clause = clause.strip()
        if not clause:
            continue
        m = _PAIR.match(clause) or _ARROW.match(clause)
        if not m:
            continue
        a, b = re.sub(r"\s+", " ", m.group("a")).strip(), re.sub(r"\s+", " ", m.group("b")).strip()
        if not a or not b or a == b or len(a) > MAX_FIX_WORD or len(b) > MAX_FIX_WORD or _NOT_A_WORD.search(a):
            continue
        if {"from": a, "to": b} not in pairs:
            pairs.append({"from": a, "to": b})
    return {"pairs": pairs, "how": "pattern" if pairs else "none"}
