"""會議用詞與會議專用換字：資料目錄裡的 `meeting-terms.json`，只給會議用，口述完全不讀。

檔案格式（UTF-8 JSON，人看得懂、畫面之後會來讀寫）：

    {
      "version": 1,
      "terms": ["會員方案", "訪客", "Acme Bot"],
      "replacements": [
        {"from": "會圓方案", "to": "會員方案"},
        {"from": "Akme Bot", "to": "Acme Bot"}
      ]
    }

- terms：會議辨識提示裡要先放的詞，照檔案順序；排在這場自己的 terms.txt 之後、學到的寫法與個人字庫之前。
  會議用詞用多少佔多少，剩下的照原本的順序與配額給學到的寫法、個人字庫、內建字庫；總長上限不變。
  放不下的從後面開始捨（process.json 的 meeting_terms 記放進去幾個、放不下幾個）。
- replacements：辨識之後、整理之前，把明確聽錯的字串換成正確寫法。只做一模一樣的字串取代：
  - 同一個位置有好幾條對得上時，長的先換；換出來的字不會再被別條換第二次（一次掃過）。
  - from 全是英文、數字、空白與常見符號時不分大小寫，而且前後不能緊接英文字母或數字
    （「Cloud」不會換到「Cloudflare」裡面）；含中文的照字面比對、分大小寫。
  - 不做近音推廣、不交給模型判斷。
- 壞掉的條目略過、不讓整理失敗；略過幾條記在 process.json。整個檔讀不了（不是 UTF-8、壞的 JSON、巢狀太深）就當沒有，
  原因記在 process.json 的 meeting_terms.problem。帶 BOM 的 UTF-8 照常讀。
- replacements 每一條可以多一個 "on": false（畫面上「停用」）：整理時不套，但留在檔裡。沒寫 on 就是開著。
- "not": [{"from","to"}]：使用者說「以後都不要再提」的可能聽錯的詞（suggest-fixes 不再提）。整理不讀。
- 其他沒列的欄位一律原樣保留（畫面與引擎改這個檔時都不會丟掉看不懂的欄位）。

改這個檔（畫面的會議用詞管理、replace --learn、dismiss-fix --always）一律經過 edit()：
拿資料目錄裡 .meeting-terms.lock 的檔案鎖（兩個行程同時改不會互相蓋掉）→ 讀現在的檔（讀不懂就回錯、不覆蓋）→
改 → 先寫暫存檔再換過去（權限 600）。
"""
import contextlib
import fcntl
import json
import os
import re
from pathlib import Path

FILE_NAME = "meeting-terms.json"
VERSION = 1
MAX_LEN = 40
MAX_TERMS = 200
MAX_REPLACEMENTS = 500

_ASCII_FROM = re.compile(r"[\x20-\x7e]+")


def _clean(value):
    """可以用的詞：字串、去頭尾空白、不超過 40 字、不含換行與頓號（頓號是提示的分隔）；不能用回 None。"""
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text or len(text) > MAX_LEN or any(ch in text for ch in "\n\r\t  、"):
        return None
    return text


class MeetingVocab:
    """讀好的會議用詞與換字表。沒有檔就是空的（terms、replacements 都是空清單）。"""

    def __init__(self, terms=(), replacements=(), problems=(), path=None):
        self.path = path
        self.problems = list(problems)
        self.terms = []
        seen = set()
        for t in terms:
            text = _clean(t)
            key = text and term_key(text)
            if text is None:
                self.problems.append("term")
            elif key not in seen and len(self.terms) < MAX_TERMS:
                seen.add(key)
                self.terms.append(text)
        self.replacements = []
        seen = set()
        for row in replacements:
            pair = None
            if isinstance(row, dict) and row.get("on") is False:
                continue   # 使用者停用的：留在檔裡，整理時不套（不算壞掉的條目）
            if isinstance(row, dict):
                pair = (_clean(row.get("from")), row.get("to"))
            if pair is None or pair[0] is None or not isinstance(pair[1], str) or len(pair[1]) > MAX_LEN \
                    or any(ch in pair[1] for ch in "\n\r") or pair[1] == pair[0]:
                self.problems.append("replacement")
                continue
            source = pair[0]
            key = from_key(source)
            if key in seen or len(self.replacements) >= MAX_REPLACEMENTS:
                continue
            seen.add(key)
            self.replacements.append((source, pair[1]))
        self._pattern = self._compile()

    def __bool__(self):
        return bool(self.terms or self.replacements)

    def _compile(self):
        if not self.replacements:
            return None
        order = sorted(range(len(self.replacements)), key=lambda i: -len(self.replacements[i][0]))
        return re.compile("|".join(rf"(?P<r{i}>{pattern_body(self.replacements[i][0])})" for i in order))

    def apply(self, text):
        """回傳 (換過的字, 每條換了幾次 {索引: 次數})。沒有換字表或沒對上就原樣回傳。"""
        if self._pattern is None or not text:
            return text, {}
        hits = {}

        def swap(match):
            i = int(match.lastgroup[1:])
            hits[i] = hits.get(i, 0) + 1
            return self.replacements[i][1]
        return self._pattern.sub(swap, text), hits


def pattern_body(source):
    """一個錯的寫法要怎麼比對（換字表、整場取代、取代預覽共用這一套）：
    全是英文、數字、空白與常見符號時不分大小寫、前後不能緊接英文字母或數字（中間的空白可多可少）；含中文的照字面比對。"""
    if _ASCII_FROM.fullmatch(source):
        body = r"\s*".join(re.escape(w) for w in source.split()) if " " in source else re.escape(source)
        return rf"(?i:(?<![A-Za-z0-9]){body}(?![A-Za-z0-9]))"
    return re.escape(source)


def match_pattern(source):
    return re.compile(pattern_body(source))


def term_key(text):
    return re.sub(r"\s", "", text).casefold()


def from_key(text):
    return text.casefold() if _ASCII_FROM.fullmatch(text) else text


def path_for(data_dir):
    return Path(data_dir).expanduser() / FILE_NAME


def load(data_dir):
    """讀資料目錄裡的 meeting-terms.json。沒有檔、讀不到 data_dir 都回空的。
    讀檔或解析出任何錯（不是 UTF-8、巢狀太深、內容型別怪）一律當成沒有這個檔，原因放在 problems（process.json 會記）。
    帶 BOM 的 UTF-8 照常讀。"""
    if data_dir is None:
        return MeetingVocab()
    try:
        path = path_for(data_dir)
    except Exception as exc:
        return MeetingVocab(problems=[f"bad_path {type(exc).__name__}"])
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return MeetingVocab(path=path)
    except Exception as exc:
        return MeetingVocab(problems=[f"unreadable {type(exc).__name__}"], path=path)
    try:
        text = raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        return MeetingVocab(problems=["not_utf8"], path=path)
    try:
        data = json.loads(text)
    except RecursionError:
        return MeetingVocab(problems=["too_deep"], path=path)
    except Exception:
        return MeetingVocab(problems=["bad_json"], path=path)
    try:
        if not isinstance(data, dict):
            return MeetingVocab(problems=["not_object"], path=path)
        terms = data.get("terms") if isinstance(data.get("terms"), list) else []
        rows = data.get("replacements") if isinstance(data.get("replacements"), list) else []
        problems = [f"{k}_not_list" for k in ("terms", "replacements") if k in data and not isinstance(data[k], list)]
        return MeetingVocab(terms, rows, problems, path=path)
    except Exception as exc:
        return MeetingVocab(problems=[f"bad_content {type(exc).__name__}"], path=path)


def from_engine(engine):
    """會議中辨識與會後整理都從 Engine 的資料目錄讀（口述那條路從來不呼叫這裡）。"""
    try:
        registry = getattr(engine, "registry", None)
        return load(getattr(registry, "data_dir", None))
    except Exception as exc:
        return MeetingVocab(problems=[f"unreadable {type(exc).__name__}"])


# ---------------------------------------------------------------- 改這個檔（畫面的會議用詞管理、replace --learn、dismiss-fix --always）

LOCK_NAME = ".meeting-terms.lock"
LOCK_WAIT_S = 5.0


class TermsFileError(Exception):
    """改不成：訊息是給人看的一句話；檔案一個位元組都沒動。code：給畫面判斷的機器代號（多半是 None）。"""

    def __init__(self, *args, code=None):
        super().__init__(*args)
        self.code = code


TOO_SHORT_TO_LEARN = "too_short_to_learn"


def learn_problem(source, target, words=()):
    """「以後每一場都自動換」比這一場的取代嚴（2026-11-28 驗收第 5 條）：錯的寫法只有一個字、或一到兩個英文字母，
    或是你某個詞（會議用詞、個人字庫、這次的正確寫法）的一部分，學起來會改到很多別的詞或把那個詞改壞 → 回白話一句；可以學回 None。"""
    s = (source or "").strip()
    if len(s) == 1 or re.fullmatch(r"[A-Za-z]{1,2}", s):
        return f"「{s}」太短，學起來會改到很多別的詞"
    pattern = match_pattern(s)
    for w in list(words) + [target]:
        if isinstance(w, str) and w.strip() and term_key(w) != term_key(s) and pattern.search(w):
            return f"「{s}」是你的詞「{w.strip()}」的一部分，學起來會把「{w.strip()}」改壞"
    return None


@contextlib.contextmanager
def _locked(data_dir):
    import time
    data_dir = Path(data_dir).expanduser()
    data_dir.mkdir(parents=True, exist_ok=True)
    handle = open(data_dir / LOCK_NAME, "a+")
    try:
        deadline = time.monotonic() + LOCK_WAIT_S
        while True:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TermsFileError("會議用詞正在被另一個動作改，請再試一次")
                time.sleep(0.02)
        yield
    finally:
        handle.close()


def read_doc(data_dir):
    """嚴格讀：沒有檔回一份空的；讀不懂（不是 UTF-8、壞的 JSON、不是物件、欄位型別不對）回錯，不讓之後的寫入蓋掉使用者的東西。"""
    path = path_for(data_dir)
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return {"version": VERSION, "terms": [], "replacements": []}
    except OSError as exc:
        raise TermsFileError(f"會議用詞檔讀不到（{type(exc).__name__}），這次什麼都沒改") from exc
    try:
        doc = json.loads(raw.decode("utf-8-sig"))
    except (UnicodeDecodeError, ValueError, RecursionError) as exc:
        raise TermsFileError("會議用詞檔（meeting-terms.json）讀不懂，為了不弄丟裡面的東西，這次沒有改；請把它移走或修好再試") from exc
    if not isinstance(doc, dict):
        raise TermsFileError("會議用詞檔（meeting-terms.json）的內容不對，為了不弄丟裡面的東西，這次沒有改；請把它移走或修好再試")
    for key in ("terms", "replacements", "not"):
        if key in doc and not isinstance(doc[key], list):
            raise TermsFileError(f"會議用詞檔的「{key}」不是清單，為了不弄丟裡面的東西，這次沒有改；請把它移走或修好再試")
    return doc


def _write_doc(data_dir, doc):
    path = path_for(data_dir)
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    raw = (json.dumps(doc, ensure_ascii=False, indent=1) + "\n").encode("utf-8")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "wb") as handle:
            handle.write(raw)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            tmp.unlink()
        raise


def edit(data_dir, change):
    """拿鎖 → 嚴格讀 → change(doc)（就地改；回傳 False 表示沒變、不寫）→ 原子寫入。回傳改完的 doc。"""
    with _locked(data_dir):
        doc = read_doc(data_dir)
        if change(doc) is not False:
            doc.setdefault("version", VERSION)
            try:
                _write_doc(data_dir, doc)
            except OSError as exc:
                raise TermsFileError(f"會議用詞檔寫不進去（{type(exc).__name__}），這次什麼都沒改") from exc
        return doc


def raw_bytes(data_dir):
    """現在的檔案位元組（沒有檔是 None）：退回用。"""
    try:
        return path_for(data_dir).read_bytes()
    except FileNotFoundError:
        return None


def restore_bytes(data_dir, raw):
    """退回：把檔案放回某個時候的位元組（None＝刪掉）。拿同一把鎖。"""
    with _locked(data_dir):
        path = path_for(data_dir)
        if raw is None:
            path.unlink(missing_ok=True)
            return
        tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
        try:
            fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "wb") as handle:
                handle.write(raw)
            os.chmod(tmp, 0o600)
            os.replace(tmp, path)
        except BaseException:
            with contextlib.suppress(OSError):
                tmp.unlink()
            raise


def check_word(text, what="詞"):
    """畫面送來的一個詞：去頭尾空白、不能空、不超過 40 字、不含換行、tab、頓號。不行回錯。"""
    clean = _clean(text) if isinstance(text, str) else None
    if clean is None:
        if not isinstance(text, str) or not text.strip():
            raise TermsFileError(f"{what}不能是空的")
        if len(text.strip()) > MAX_LEN:
            raise TermsFileError(f"{what}太長了（最多 {MAX_LEN} 個字）")
        raise TermsFileError(f"{what}裡不能有換行、tab 或頓號「、」")
    return clean


def add_term(doc, text):
    text = check_word(text, "會議用詞")
    rows = doc.setdefault("terms", [])
    if any(isinstance(t, str) and term_key(t) == term_key(text) for t in rows):
        return False
    if sum(1 for t in rows if isinstance(t, str)) >= MAX_TERMS:
        raise TermsFileError(f"會議用詞最多 {MAX_TERMS} 個")
    rows.append(text)


def remove_term(doc, text):
    key = term_key((text or "").strip())
    rows = doc.get("terms") or []
    keep = [t for t in rows if not (isinstance(t, str) and term_key(t) == key)]
    if len(keep) == len(rows):
        raise TermsFileError(f"會議用詞裡沒有「{(text or '').strip()}」")
    doc["terms"] = keep


def _same_from(row, source):
    return isinstance(row, dict) and isinstance(row.get("from"), str) and from_key(row["from"].strip()) == from_key(source)


def add_replacement(doc, source, target):
    source = check_word(source, "錯的寫法")
    target = check_word(target, "正確寫法")
    if source == target:
        raise TermsFileError("錯的寫法跟正確寫法一樣")
    rows = doc.setdefault("replacements", [])
    for row in rows:
        if _same_from(row, source):
            if row.get("to") == target and row.get("on") is not False and row.get("from") == source:
                return False
            row.update({"from": source, "to": target})
            row.pop("on", None)   # 重新學一次＝打開
            return
    if len(rows) >= MAX_REPLACEMENTS:
        raise TermsFileError(f"自動換字最多 {MAX_REPLACEMENTS} 條")
    rows.append({"from": source, "to": target})


def remove_replacement(doc, source):
    rows = doc.get("replacements") or []
    keep = [r for r in rows if not _same_from(r, (source or "").strip())]
    if len(keep) == len(rows):
        raise TermsFileError(f"自動換字裡沒有「{(source or '').strip()}」")
    doc["replacements"] = keep


def toggle_replacement(doc, source, on):
    hit = [r for r in doc.get("replacements") or [] if _same_from(r, (source or "").strip())]
    if not hit:
        raise TermsFileError(f"自動換字裡沒有「{(source or '').strip()}」")
    if (hit[0].get("on") is not False) == bool(on):
        return False
    if on:
        hit[0].pop("on", None)
    else:
        hit[0]["on"] = False


def add_not(doc, source, target):
    rows = doc.setdefault("not", [])
    if any(isinstance(r, dict) and r.get("from") == source and r.get("to") == target for r in rows):
        return False
    rows.append({"from": source, "to": target})


def remove_not(doc, source, target):
    rows = doc.get("not") or []
    keep = [r for r in rows if not (isinstance(r, dict) and r.get("from") == source and r.get("to") == target)]
    if len(keep) == len(rows):
        raise TermsFileError(f"「不要再提」裡沒有「{source} → {target}」")
    doc["not"] = keep


def not_pairs(doc_or_none):
    rows = (doc_or_none or {}).get("not") if isinstance(doc_or_none, dict) else None
    return {(r["from"], r["to"]) for r in rows or [] if isinstance(r, dict) and isinstance(r.get("from"), str) and isinstance(r.get("to"), str)}


def loose_doc(data_dir):
    """寬鬆讀（只看不改的地方用）：讀不懂回 (None, 原因)。"""
    try:
        return read_doc(data_dir), None
    except TermsFileError as exc:
        return None, str(exc)


def show(data_dir):
    """給畫面的整份：terms、replacements（含 on）、not、problems（讀不懂的話講原因；壞掉的條目講幾條略過）。"""
    doc, problem = loose_doc(data_dir)
    if doc is None:
        return {"terms": [], "replacements": [], "not": [], "problems": [problem]}
    terms, replacements, problems = [], [], []
    bad = 0
    for t in doc.get("terms") or []:
        clean = _clean(t)
        if clean is None:
            bad += 1
        else:
            terms.append({"text": clean})
    for r in doc.get("replacements") or []:
        source = _clean(r.get("from")) if isinstance(r, dict) else None
        target = r.get("to") if isinstance(r, dict) else None
        if source is None or not isinstance(target, str) or not target.strip() or target == source:
            bad += 1
            continue
        replacements.append({"from": source, "to": target, "on": r.get("on") is not False})
    if bad:
        problems.append(f"有 {bad} 條寫法看不懂，整理時會略過")
    nots = [{"from": a, "to": b} for a, b in sorted(not_pairs(doc))]
    return {"terms": terms, "replacements": replacements, "not": nots, "problems": problems}
