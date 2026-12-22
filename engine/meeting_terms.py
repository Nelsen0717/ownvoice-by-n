"""同一場裡同音不同寫法的專有名詞（路名、店名、產品名）：能可靠判斷哪個對才提「寫法建議」，沒把握就不提。

辨識模型常把同一個沒聽過的詞在一場裡寫成好幾種（例如路名被寫成三種），每一種都不是正確寫法。這裡只做一件很窄的事：
1. 只看 3–4 個字、全是漢字、而且系統斷詞不認得的詞（readings.is_word 是 False）。系統斷詞與讀音都用 macOS 內建服務，
   不連網、不加套件；服務不在就整步不做。
2. 同一場裡至少兩種寫法、讀起來幾乎一樣：每個字的讀音相同（捲舌與不捲舌、-n 與 -ng 算一樣，見 readings._near），
   最多允許一個字只差在 l／r／n 開頭（路／如這種）。
3. 把這幾種寫法每個位置出現過的字排列組合，剛好只有一個組合是系統認得的詞，而且它跟至少一種寫法讀音完全一樣，才建議改成它。
   兩個以上的組合都是詞、或一個都不是，就不提。正確寫法沒在這場出現過任何一個字時，這裡也猜不到（只會不提，不會亂提）。
4. 只產生建議（notes.json 的 suggestions.fixes，kind="term"），使用者按了才改那一句的那個位置；三份 md 不受影響。
"""
import itertools
import re
import time

import readings

HAN_RUN = re.compile(r"[一-鿿]+")
SIZES = (3, 4)
MAX_COMBOS = 64
MAX_FIXES = 12
TIME_BUDGET_S = 20.0     # 系統斷詞一次約 0.1 毫秒；很長、生詞很多的會議超過就整步不做（只是建議，不拖慢整理）
MAX_BUCKET = 8          # 同一個讀音有八種以上寫法：多半是常見音節湊出來的，不是同一個詞


def _initial_swap(a, b):
    """兩個音節只差在開頭的 l／r／n（路 lu／如 ru）。"""
    return a != b and a[1:] == b[1:] and {a[:1], b[:1]} <= {"l", "r", "n"}


def _variant(ra, rb):
    """兩種寫法的讀音：每個字都一樣（容許台灣常見的捲舌、前後鼻音不分），最多一個字只差 l／r／n 開頭。"""
    if len(ra) != len(rb):
        return False
    loose = 0
    for a, b in zip(ra, rb):
        if readings._near(a) == readings._near(b):
            continue
        if _initial_swap(a, b):
            loose += 1
            continue
        return False
    return loose <= 1


def _loose_key(syllables):
    return tuple(re.sub(r"^[lrn]", "L", readings._near(x)) for x in syllables)


def _candidates(segments, budget=TIME_BUDGET_S):
    """[(寫法, 第幾句, 位置)]：系統斷詞不認得、前後剛好是斷詞邊界的 3–4 字漢字片段。服務不在或超過時間回 None。"""
    out = []
    deadline = time.monotonic() + budget
    for i, seg in enumerate(segments):
        if time.monotonic() > deadline:
            return None
        if seg.get("failed"):
            continue
        text = seg.get("text") or ""
        edges = readings.word_boundaries(text)
        if edges is None:
            return None
        for run in HAN_RUN.finditer(text):
            for n in SIZES:
                for a in range(run.start(), run.end() - n + 1):
                    b = a + n
                    if a not in edges or b not in edges:
                        continue
                    word = text[a:b]
                    if readings.is_word(word) is not False:
                        continue
                    if readings.readings(word) is None:
                        continue
                    out.append((word, i, a))
    return out


def term_fixes(segments, known=()):
    """回傳 [{"heard","name","segment","offset","start","end","kind":"term"}]；做不到（系統服務不在）或沒把握就回 []。
    known：已經是正確寫法的詞（個人字庫），本來就不會被建議改掉。"""
    if readings.readings("測試") is None:
        return []
    found = _candidates(segments)
    if not found:
        return []
    spellings = {}
    for word, i, a in found:
        spellings.setdefault(word, []).append((i, a))
    sound = {w: readings.readings(w) for w in spellings}
    # 先按「寬鬆讀音」分桶（l／r／n 開頭當成一樣），只在同一桶裡兩兩比：長會議裡沒聽過的詞很多時不會變成兩兩全比
    buckets = {}
    for w in sorted(spellings):
        buckets.setdefault(_loose_key(sound[w]), []).append(w)
    groups = []
    for words in buckets.values():
        if len(words) < 2 or len(words) > MAX_BUCKET:
            continue
        seen = set()
        for w in words:
            if w in seen:
                continue
            group = [w] + [v for v in words if v != w and v not in seen and _variant(sound[w], sound[v])]
            # 群裡每兩種都要互相是變體（不讓 A~B、B~C 把 A 和 C 串在一起）
            if len(group) >= 2 and all(_variant(sound[x], sound[y]) for x, y in itertools.combinations(group, 2)):
                groups.append(group)
                seen.update(group)
    fixes = []
    for group in groups:
        n = len(group[0])
        options = [sorted({w[k] for w in group}) for k in range(n)]
        total = 1
        for o in options:
            total *= len(o)
        if total > MAX_COMBOS:
            continue
        combos = ["".join(c) for c in itertools.product(*options)]
        real = [c for c in combos if c not in group and readings.is_word(c)]
        if len(real) != 1:
            continue
        target = real[0]
        tr = readings.readings(target)
        if tr is None or not any(all(readings._near(a) == readings._near(b) for a, b in zip(tr, sound[w])) for w in group):
            continue
        for w in group:
            if w in known:
                continue
            for i, a in spellings[w]:
                seg = segments[i]
                fixes.append({"kind": "term", "heard": w, "name": target, "segment": i, "offset": a,
                              "start": seg["start"], "end": seg["end"]})
    fixes.sort(key=lambda f: (f["start"], f["offset"]))
    return fixes[:MAX_FIXES]
