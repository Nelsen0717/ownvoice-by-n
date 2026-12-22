"""會後記錄頁改字（2026-11-28 第一批）：改一句、一模一樣的字串整場取代（先看再改、可跳過幾處、可學起來）。
全本機、不叫模型；模型永遠不碰逐字稿的字。入口在 meeting_names.py（edit-line、replace-preview、replace）。

- 取代只做一模一樣的字串，比對跟會議換字表同一套（meeting_vocab.pattern_body：中文照字、英文不分大小寫而且要字邊界），
  不做近音推廣。只改預覽列過、而且沒被跳過的位置；預覽之後這場又被改過（位置對不上）就回錯、什麼都不改。
- 改的範圍：逐字稿每一句、重點（小標與每一點）、待辦、概述、標題；「你記的」（使用者自己打的隨手記）不列、不改。
- 每一句原本聽到的字留在 heard（跟 text 一樣時拿掉）；被人改過的句子 edited=true。開始結束時間一律不動，
  所以「點一句聽原聲」不受影響。
- 每一次改字照順序記在 notes.json 的 word_edits；summarized_edits 是「重點是照前幾筆改字之後的字寫的」。
  重新整理時 apply_word_edits 在重點整理之前照著做回去（meeting.process_session）。
- 每個動作都走 meeting_review._action：拿這場的鎖、先存改之前的樣子、做不完一個檔都不改、可以 undo；
  --learn 改到的 meeting-terms.json 也存在同一份快照裡，undo 一起放回。
"""
import hashlib
import json
import re
import unicodedata
from pathlib import Path

import meeting
import meeting_outline
import meeting_review
import meeting_speakers
import meeting_vocab

CONTEXT = 12
MAX_LINE = 2000
MAX_WORD = 200
YOURS = "你記的"
WORD_OPS = ("replace", "edit_line")
SECTION = {"overview": "概述", "topic": "重點", "points": "重點", "actions": "待辦"}


class EditError(meeting_review.ReviewError):
    """做不成：訊息是給人看的一句話。"""


# ---------------------------------------------------------------- 共用

def _texts(folder):
    folder = Path(folder)
    transcript = meeting.read_json(folder / "transcript.json")
    notes = meeting.read_json(folder / "notes.json")
    if not isinstance(transcript, dict) or not transcript or not isinstance(notes, dict) or not notes:
        raise EditError(meeting.cannot_edit(folder))
    return transcript, notes


def _need_processed(folder):
    folder = meeting_review.check_files(folder)
    if meeting.session_kind(folder) != "processed":
        raise EditError(meeting.cannot_edit(folder))
    notes = meeting.read_json(folder / "notes.json")
    if isinstance(notes, dict) and notes.get("only_user_notes"):
        raise EditError("這場還沒整理好，整理完才能改字")
    return folder


def _settle(seg, before):
    """一句被改過：原本聽到的（第一次改之前的字）留在 heard、標 edited；改回跟原本一樣就兩個都拿掉。"""
    if "heard" not in seg:
        seg["heard"] = before
    if seg.get("text") == seg.get("heard"):
        seg.pop("heard", None)
        seg.pop("edited", None)
    else:
        seg["edited"] = True


def _rebuild_paragraphs(transcript):
    """段落從句子重組，跟會後整理同一種做法（併段之後再收重複）。"""
    paragraphs = meeting.build_paragraphs(transcript.get("segments") or [])
    for para in paragraphs:
        if not para.get("failed"):
            para["text"], _ = meeting.collapse_repeats(para["text"])
    transcript["paragraphs"] = [{k: v for k, v in p.items() if k != "parts"} for p in paragraphs]


def word_edits(notes):
    rows = notes.get("word_edits") if isinstance(notes, dict) else None
    return [r for r in rows if isinstance(r, dict) and r.get("op") in WORD_OPS] if isinstance(rows, list) else []


def _summarized(notes):
    n = notes.get("summarized_edits") if isinstance(notes, dict) else None
    return n if isinstance(n, int) and not isinstance(n, bool) and n >= 0 else 0


def stale_info(notes):
    """給畫面：重點是不是照舊的字寫的。edits_since_summary＝上次整理重點之後，逐字稿改了幾處；
    notes_stale＝那之後有用「改這句」改過（取代會連重點一起換，改這句不會）。"""
    rows = word_edits(notes)[_summarized(notes):]
    count = sum(int(r.get("changed") or 0) if r["op"] == "replace" else 1 for r in rows)
    return {"notes_stale": any(r["op"] == "edit_line" for r in rows), "edits_since_summary": count}


def _log(notes, row):
    rows = notes.get("word_edits") if isinstance(notes.get("word_edits"), list) else []
    rows.append(row)
    notes["word_edits"] = rows


# ---------------------------------------------------------------- 改一句

LINE_TOLERANCE = 0.005


# 終端機的控制序列整段拿掉（不能只剝 ESC、留下「[0m」）：CSI（ESC [ 或 0x9B 開頭）、OSC（ESC ] 到 BEL 或 ESC \）、其他兩個字的 ESC 序列
_ESCAPE_SEQ = re.compile(r"(?:\x1b\[|\x9b)[0-?]*[ -/]*[@-~]|(?:\x1b\]|\x9d)[^\x07\x1b\x9c]*(?:\x07|\x1b\\|\x9c)?|\x1b[ -/]*[0-~]")


def _clean_line(text):
    """新的整句：tab 換成空白；拿掉終端機控制序列（整段）、換行以外的控制字元（Cc）、零寬與其他看不見的格式字元（Cf：U+200B、U+FEFF、U+2060…）。
    換行另外回錯。"""
    text = _ESCAPE_SEQ.sub("", (text or "").replace("\t", " "))
    return "".join(ch for ch in text if ch in "\n\r" or unicodedata.category(ch) not in ("Cc", "Cf")).strip()


def find_line(segs, at_seconds, end=None, index=None):
    """認「這一句」本身（2026-11-28 驗收第 3 條）：給了的條件全部要對得上同一句。
    有 end：開始與結束都要對上（容許 0.005 秒）；沒有 end（舊寫法）：蓋到 at_seconds 的句子。index 有給就要是那一句。
    剛好一句才回 (index, seg)，否則回 None。"""
    hits = []
    for i, s in enumerate(segs):
        if not isinstance(s, dict) or s.get("failed") or not meeting._num(s.get("start")) or not meeting._num(s.get("end")):
            continue
        if index is not None and i != index:
            continue
        if end is not None:
            ok = abs(s["start"] - at_seconds) <= LINE_TOLERANCE and abs(s["end"] - end) <= LINE_TOLERANCE
        else:
            ok = s["start"] <= at_seconds < s["end"]
        if ok:
            hits.append((i, s))
    return hits[0] if len(hits) == 1 else None


def edit_line(folder, at_seconds, text, end=None, index=None):
    """把「這一句」整句換成 text（只改字，時間、說話者不動）。可以 undo。
    這一句用開始秒數＋end＋index 認（find_line）；對不上或不只一句回 line_not_found、什麼都不改。"""
    folder = _need_processed(folder)
    text = _clean_line(text)
    if not text:
        raise EditError("這一句不能改成空的")
    if len(text) > MAX_LINE:
        raise EditError(f"這一句太長了（最多 {MAX_LINE} 個字）")
    if any(ch in text for ch in "\n\r\u2028\u2029"):
        raise EditError("一句裡不能有換行")
    transcript, notes = _texts(folder)
    segs = transcript.get("segments") or []
    found = find_line(segs, at_seconds, end=end, index=index)
    if found is None:
        raise EditError("找不到這一句（這場可能剛被改過，或這個時間有不只一句），請重新整理畫面再試", code="line_not_found")
    index, seg = found
    if seg.get("text") == text:
        return {"line": _line(index, seg), "changed": False, **stale_info(notes)}
    seen = (json.dumps(transcript, sort_keys=True), json.dumps(notes, sort_keys=True))
    with meeting_review._action(folder, "edit_line"):
        _unchanged(folder, seen)
        before = seg.get("text") or ""
        seg["text"] = text
        _settle(seg, before)
        meeting_outline.sync_quotes(notes, index, before, text)
        for f in meeting.suggestions_of(notes).get("fixes") or []:   # 這一句的寫法建議位置已經對不上了
            if f["segment"] == index and not f.get("superseded"):
                f["superseded"] = True
        _log(notes, {"op": "edit_line", "start": seg["start"], "end": seg["end"], "source": seg.get("source"),
                     "before": before, "text": text})
        _rebuild_paragraphs(transcript)
        meeting.write_json(folder / "transcript.json", transcript)
        meeting.write_json(folder / "notes.json", notes)
        meeting.rerender(folder)
    return {"line": _line(index, seg), "changed": True, **stale_info(notes)}


def _line(index, seg):
    out = {"index": index, "start": seg["start"], "end": seg["end"], "text": seg.get("text") or "", "edited": bool(seg.get("edited"))}
    if isinstance(seg.get("heard"), str) and seg["heard"] != out["text"]:
        out["heard"] = seg["heard"]
    return out


def _unchanged(folder, seen):
    transcript = meeting.read_json(Path(folder) / "transcript.json")
    notes = meeting.read_json(Path(folder) / "notes.json")
    if (json.dumps(transcript, sort_keys=True), json.dumps(notes, sort_keys=True)) != seen:
        raise EditError("這場剛剛被改過，請再試一次")


# ---------------------------------------------------------------- 整場取代：先看

def _known_words(folder, data_dir):
    """「你的詞」：會議用詞（meeting-terms.json 的 terms）＋這一場的 terms.txt＋個人字庫裡的名稱（只讀，不改口述的任何檔）。"""
    words = []
    if data_dir is not None:
        words += meeting_vocab.load(data_dir).terms
    if folder is not None:
        words += meeting.read_terms(folder)
    if data_dir is not None:
        try:
            from personal import vocabulary_path
            personal = json.loads(vocabulary_path(data_dir).read_text(encoding="utf-8"))
            words += [t for t in personal.get("terms") or [] if isinstance(t, str) and t.strip()]
        except (OSError, ValueError, AttributeError):
            pass
    return list(dict.fromkeys(w.strip() for w in words if isinstance(w, str) and w.strip()))


def _check_pair(source, target):
    source, target = (source or "").strip(), (target or "").strip()
    if not source:
        raise EditError("要改的字不能是空的")
    if not target:
        raise EditError("要換成的字不能是空的")
    if source == target:
        raise EditError("要改的字跟要換成的字一樣")
    if len(source) > MAX_WORD or len(target) > MAX_WORD:
        raise EditError(f"字太長了（最多 {MAX_WORD} 個字）")
    if any(ch in source + target for ch in "\n\r  "):
        raise EditError("要改的字裡不能有換行")
    return source, target


def _context(text, a, b):
    return text[max(0, a - CONTEXT):a], text[b:b + CONTEXT]


def _inside(text, a, b, words):
    """這一處是不是某個比它長的詞的一部分（例如要改「員」、這裡是「會員」）：回那個詞，沒有回 None。"""
    for w in words:
        if len(w) <= b - a:
            continue
        start = text.find(w, max(0, a - len(w) + 1))
        while start != -1 and start <= a:
            if start + len(w) >= b:
                return w
            start = text.find(w, start + 1)
    return None


def find_hits(folder, source, data_dir=None, transcript=None, notes=None):
    """這一場裡每一處 source（一模一樣的字串）：逐字稿每一句、重點、待辦、概述、標題。只讀。
    每一處帶內部欄位（_where、_i、_k、_a、_b）給 replace 用；給畫面前拿掉。"""
    folder = Path(folder)
    if transcript is None or notes is None:
        transcript, notes = _texts(folder)
    pattern = meeting_vocab.match_pattern(source)
    info = meeting.read_json(folder / "speakers.json")
    labels = meeting_speakers.display_labels(info) if isinstance(info, dict) else {}
    hits = []
    for i, seg in enumerate(transcript.get("segments") or []):
        if not isinstance(seg, dict) or seg.get("failed") or not isinstance(seg.get("text"), str):
            continue
        for nth, m in enumerate(pattern.finditer(seg["text"])):
            before, after = _context(seg["text"], m.start(), m.end())
            hits.append({"id": f"t:{i}:{m.start()}", "where": "transcript", "line": i, "start": seg.get("start"),
                         "speaker": labels.get(seg.get("speaker")), "before": before, "match": m.group(0), "after": after,
                         "_where": "transcript", "_i": i, "_a": m.start(), "_b": m.end(), "_nth": nth})
    title = notes.get("title") if isinstance(notes.get("title"), str) else None
    if title:
        for m in pattern.finditer(title):
            before, after = _context(title, m.start(), m.end())
            hits.append({"id": f"ti:0:{m.start()}", "where": "title", "before": before, "match": m.group(0), "after": after,
                         "_where": "title", "_a": m.start(), "_b": m.end()})
    for part, i, k, text, topic in _note_texts(notes):
        for m in pattern.finditer(text):
            before, after = _context(text, m.start(), m.end())
            row = {"id": f"n:{part}:{i}:{m.start()}", "where": "notes", "section": SECTION[part],
                   "before": before, "match": m.group(0), "after": after, "_where": part, "_i": i, "_k": k, "_a": m.start(), "_b": m.end()}
            if topic is not None:
                row["topic"] = topic
            hits.append(row)
    # 新整理（0.9.19）的模型字：這一場在談什麼、議題標題與重點、還沒談完的。說定與要做的 quote 是逐字稿的字，跟著那一句換
    for part, i, k, text, topic in meeting_outline.note_texts(notes):
        for m in pattern.finditer(text):
            before, after = _context(text, m.start(), m.end())
            row = {"id": f"o:{part}:{i}:{m.start()}", "where": "outline", "section": meeting_outline.SECTION[part],
                   "before": before, "match": m.group(0), "after": after, "_where": "o:" + part, "_i": i, "_k": k,
                   "_a": m.start(), "_b": m.end()}
            if topic is not None:
                row["topic"] = topic
            hits.append(row)
    return hits


def _note_texts(notes):
    """(部位, 編號, 第幾節, 字, 小標)：概述、每一節的小標與每一點、待辦。「你記的」那一節整節略過。"""
    out = []
    if isinstance(notes.get("overview"), str) and notes["overview"]:
        out.append(("overview", 0, None, notes["overview"], None))
    flat = 0
    for k, sec in enumerate(notes.get("sections") or []):
        if not isinstance(sec, dict) or sec.get("title") == YOURS:
            continue
        if isinstance(sec.get("title"), str) and sec["title"]:
            out.append(("topic", k, k, sec["title"], None))
        for j, p in enumerate(sec.get("points") or []):
            if isinstance(p, dict) and isinstance(p.get("text"), str) and "wall" not in p:
                out.append(("points", flat, (k, j), p["text"], sec.get("title")))
            flat += 1
    for i, a in enumerate(notes.get("actions") or []):
        if isinstance(a, dict) and isinstance(a.get("text"), str):
            out.append(("actions", i, i, a["text"], None))
    return out


def _check_code(hits):
    return hashlib.sha1(json.dumps([(h["id"], h["match"]) for h in hits], ensure_ascii=False).encode()).hexdigest()[:12]


def _learned(data_dir, source, target):
    if data_dir is None:
        return False
    rows = meeting_vocab.load(data_dir).replacements
    return any(meeting_vocab.from_key(a) == meeting_vocab.from_key(source) and b == target for a, b in rows)


def _public(h):
    return {k: v for k, v in h.items() if not k.startswith("_")}


def replace_preview(folder, source, target, data_dir=None):
    """只看不改：每一處在哪（逐字稿第幾句、幾秒、誰說的；或重點的哪一節）、前後各最多 12 個字。"""
    folder = _need_processed(folder)
    source, target = _check_pair(source, target)
    transcript, notes = _texts(folder)
    hits = find_hits(folder, source, data_dir, transcript, notes)
    words = _known_words(folder, data_dir)
    warnings = []
    if len(source) == 1:
        warnings.append(f"『{source}』只有一個字，會改到很多別的詞")
    inside = {}
    for h in hits:
        text = _hit_text(transcript, notes, h)
        bigger = [w for w in words + [target] if source in w and w != source]
        w = _inside(text, h["_a"], h["_b"], bigger) if text is not None else None
        if w:
            h["inside"] = w
            inside[w] = inside.get(w, 0) + 1
    for w, n in inside.items():
        if w == target:
            warnings.append(f"有 {n} 處本來就是「{w}」，改了會變成別的字；建議取消勾這幾處")
        else:
            warnings.append(f"有 {n} 處是你的詞「{w}」的一部分，改了會改壞那個詞；建議取消勾這幾處")
    return {"from": source, "to": target, "total": len(hits), "learned": _learned(data_dir, source, target),
            "hits": [_public(h) for h in hits], "warnings": warnings, "check": _check_code(hits)}


def _hit_text(transcript, notes, h):
    where = h["_where"]
    if where == "transcript":
        return transcript["segments"][h["_i"]].get("text")
    if where == "title":
        return notes.get("title")
    if where == "overview":
        return notes.get("overview")
    if where == "topic":
        return notes["sections"][h["_k"]].get("title")
    if where == "points":
        k, j = h["_k"]
        return notes["sections"][k]["points"][j].get("text")
    if where.startswith("o:"):
        return meeting_outline.text_at(notes, where[2:], h["_k"])
    return notes["actions"][h["_k"]].get("text")


# ---------------------------------------------------------------- 整場取代：改

def _swap(text, spans, target):
    for a, b in sorted(spans, reverse=True):
        text = text[:a] + target + text[b:]
    return text


def replace(folder, source, target, skip=(), learn=False, check=None, data_dir=None):
    """照預覽改：skip 是預覽的 id（這幾處不改）。learn：寫進 meeting-terms.json（以後每一場整理前就換好；正確寫法不在
    會議用詞裡就加進去）。check：預覽給的 check（有給就核對這場從預覽之後沒變）。可以 undo（含學起來那一步）。"""
    folder = _need_processed(folder)
    source, target = _check_pair(source, target)
    if learn:
        try:   # 學起來的寫法要放得進會議用詞檔：先檢查，不行就什麼都不改
            meeting_vocab.check_word(source, "要改的字")
            meeting_vocab.check_word(target, "要換成的字")
        except meeting_vocab.TermsFileError as exc:
            raise EditError(f"{exc}，所以不能「以後都這樣寫」；不勾那一項就可以只改這一場") from exc
        if data_dir is None:
            raise EditError("「以後都這樣寫」需要資料目錄")
        meeting_vocab_check = meeting_vocab.loose_doc(data_dir)
        if meeting_vocab_check[0] is None:
            raise EditError(meeting_vocab_check[1])
        problem = meeting_vocab.learn_problem(source, target, _known_words(folder, data_dir))
        if problem:
            raise EditError(f"{problem}；不勾「以後都這樣寫」可以只改這一場", code=meeting_vocab.TOO_SHORT_TO_LEARN)
    skip = {s.strip() for s in skip if s and s.strip()}
    seen = None
    transcript, notes = _texts(folder)
    hits = find_hits(folder, source, data_dir, transcript, notes)
    if check and check != _check_code(hits):
        raise EditError("這場在你看過之後又改過了，請再看一次要改的地方", code="stale_preview")
    unknown = skip - {h["id"] for h in hits}
    if unknown:
        raise EditError("要跳過的位置對不上（這場可能剛被改過），請再看一次要改的地方", code="stale_preview")
    chosen = [h for h in hits if h["id"] not in skip]
    if not chosen and not learn:
        return {"changed": 0, "skipped": len(hits) - len(chosen), "notes_changed": 0, "learned": False, "title_changed": False,
                "warnings": []}
    seen = (json.dumps(transcript, sort_keys=True), json.dumps(notes, sort_keys=True))
    with meeting_review._action(folder, "replace", data_dir, touches_terms=learn):
        _unchanged(folder, seen)
        segs = transcript.get("segments") or []
        by_seg, by_note, title_spans = {}, {}, []
        for h in chosen:
            if h["_where"] == "transcript":
                by_seg.setdefault(h["_i"], []).append((h["_a"], h["_b"]))
            elif h["_where"] == "title":
                title_spans.append((h["_a"], h["_b"]))
            else:
                key = (h["_where"], tuple(h["_k"]) if h["_where"] in ("points", "o:points") else h["_k"])
                by_note.setdefault(key, []).append((h["_a"], h["_b"]))
        for i, spans in by_seg.items():
            before = segs[i]["text"]
            segs[i]["text"] = _swap(before, spans, target)
            _settle(segs[i], before)
            meeting_outline.sync_quotes(notes, i, before, segs[i]["text"], spans, target)
        for f in meeting.suggestions_of(notes).get("fixes") or []:   # 這幾句的寫法建議位置已經對不上了（跟改一句同一套）
            if f.get("segment") in by_seg and not f.get("superseded"):
                f["superseded"] = True
        for (where, k), spans in by_note.items():
            if where.startswith("o:"):
                meeting_outline.set_text(notes, where[2:], k, _swap(meeting_outline.text_at(notes, where[2:], k), spans, target))
            elif where == "overview":
                notes["overview"] = _swap(notes["overview"], spans, target)
            elif where == "topic":
                notes["sections"][k]["title"] = _swap(notes["sections"][k]["title"], spans, target)
            elif where == "points":
                p = notes["sections"][k[0]]["points"][k[1]]
                p["text"] = _swap(p["text"], spans, target)
            else:
                notes["actions"][k]["text"] = _swap(notes["actions"][k]["text"], spans, target)
        skipped = [{"start": segs[h["_i"]].get("start"), "end": segs[h["_i"]].get("end"), "source": segs[h["_i"]].get("source"),
                    "nth": h["_nth"]} for h in hits if h["id"] in skip and h["_where"] == "transcript"]
        changed = sum(len(v) for v in by_seg.values())
        notes_changed = sum(len(v) for v in by_note.values())
        warnings = []
        if title_spans:
            new_title = _swap(notes["title"], title_spans, target).strip()
            if len(new_title) > meeting_review.MAX_TITLE:   # 截斷會切掉跟取代無關的字：標題不換
                warnings.append(f"換完標題會超過 {meeting_review.MAX_TITLE} 個字，標題沒有換")
                title_spans = []
            else:
                _set_title(folder, notes, transcript, new_title)
        if changed or notes_changed or title_spans:
            _log(notes, {"op": "replace", "from": source, "to": target, "changed": changed, "notes_changed": notes_changed,
                         **({"skip": skipped} if skipped else {}), **({"learn": True} if learn else {})})
        if changed:
            _rebuild_paragraphs(transcript)
        meeting.write_json(folder / "transcript.json", transcript)
        meeting.write_json(folder / "notes.json", notes)
        meeting.rerender(folder)
        learned = False
        if learn:
            def change(doc):
                a = meeting_vocab.add_replacement(doc, source, target)
                b = meeting_vocab.add_term(doc, target)
                return False if a is False and b is False else None
            try:
                meeting_vocab.edit(data_dir, change)
            except meeting_vocab.TermsFileError as exc:
                raise EditError(str(exc)) from exc
            learned = True
    return {"changed": changed, "skipped": len(hits) - len(chosen), "notes_changed": notes_changed, "learned": learned,
            "title_changed": bool(title_spans), "warnings": warnings}


def _set_title(folder, notes, transcript, title):
    """標題裡的字被取代：當成使用者自己取的標題（之後重新整理也不會被蓋掉），跟 set-title 寫一樣的幾個地方。"""
    title = title.strip() or notes.get("title")
    record = meeting.read_title_record(folder) or {"user": None, "auto": None}
    meeting.write_title_record(folder, user=title, auto=record.get("auto"))
    session = meeting.read_json(folder / "session.json")
    if isinstance(session, dict):
        session.update(title=title, title_source="user")
        meeting.write_json(folder / "session.json", session)
    notes["title"], notes["title_source"] = title, "user"
    transcript["title"] = title


# ---------------------------------------------------------------- 重新整理：在重點整理之前照著做回去

def apply_word_edits(segments, ops, learned=()):
    """segments：整理中的句子（會就地改）。ops：notes.json 的 word_edits（照順序）。
    learned：這一輪整理已經套過的會議換字 {(from_key, to)}——學起來的那一條取代，整理前換字表已經換好（跳過的位置有保護），不再做第二次。
    回傳 (做回去的 ops, 做不回去的說明)。"""
    done, lost = [], []
    live = [s for s in segments if isinstance(s, dict) and not s.get("failed") and isinstance(s.get("text"), str)]
    for op in ops or []:
        if not isinstance(op, dict):
            continue
        if op.get("op") == "replace":
            source, target = op.get("from"), op.get("to")
            if not isinstance(source, str) or not isinstance(target, str) or not source or source == target:
                lost.append("一筆取代的紀錄壞了，略過")
                continue
            if op.get("learn") and (meeting_vocab.from_key(source), target) in learned:
                done.append(op)
                continue
            pattern = meeting_vocab.match_pattern(source)
            skip = {}
            for row in op.get("skip") or []:
                if isinstance(row, dict) and meeting._num(row.get("start")) and meeting._num(row.get("end")):
                    skip.setdefault((round(float(row["start"]), 2), round(float(row["end"]), 2), row.get("source")), set()).add(row.get("nth"))
            for seg in live:
                spans = [(m.start(), m.end()) for nth, m in enumerate(pattern.finditer(seg["text"]))
                         if nth not in skip.get((round(float(seg["start"]), 2), round(float(seg["end"]), 2), seg.get("source")), ())]
                if spans:
                    before = seg["text"]
                    seg["text"] = _swap(before, spans, target)
                    _settle(seg, before)
            done.append(op)
        elif op.get("op") == "edit_line":
            hit = None
            for seg in live:
                if not meeting._num(op.get("start")) or not meeting._num(op.get("end")):
                    break
                if abs(seg["start"] - float(op["start"])) < 0.01 and abs(seg["end"] - float(op["end"])) < 0.01 \
                        and (not op.get("source") or seg.get("source") == op["source"]):
                    hit = seg
                    break
            if hit is None:
                lost.append(f"{meeting.clock(float(op.get('start') or 0))} 那一句改過的字：重新辨識之後那一句切得不一樣，對不回去")
                continue
            if hit["text"] != op.get("before") or not isinstance(op.get("text"), str):
                lost.append(f"{meeting.clock(float(op.get('start') or 0))} 那一句改過的字：重新辨識之後那一句的字不一樣，對不回去")
                continue
            hit["text"] = op["text"]
            _settle(hit, op["before"])
            done.append(op)
    return done, lost


def protected_learned(ops, vocab):
    """學起來的取代有跳過的位置：整理時換字表套到這幾句要保護那幾處。回 {(start, end, source): [(pattern, nth 集合)]}。"""
    if vocab is None or not getattr(vocab, "replacements", None):
        return {}
    active = {(meeting_vocab.from_key(a), b) for a, b in vocab.replacements}
    out = {}
    for op in ops or []:
        if not isinstance(op, dict) or op.get("op") != "replace" or not op.get("learn") or not op.get("skip"):
            continue
        if (meeting_vocab.from_key(str(op.get("from"))), op.get("to")) not in active:
            continue
        pattern = meeting_vocab.match_pattern(op["from"])
        for row in op["skip"]:
            if isinstance(row, dict) and meeting._num(row.get("start")) and meeting._num(row.get("end")):
                key = (round(float(row["start"]), 2), round(float(row["end"]), 2), row.get("source"))
                out.setdefault(key, []).append((pattern, row.get("nth")))
    return out


PLACEHOLDER = 0xF0000   # 補充私用區：逐字稿不會出現的字，當成暫時佔位


def apply_vocab_protected(vocab, text, protect):
    """套會議換字表，但 protect 列的位置（使用者在那一次取代時跳過的）原樣保留。"""
    if not protect or any(ord(ch) >= PLACEHOLDER for ch in text):
        return vocab.apply(text)
    spans = []
    for pattern, nth in protect:
        for k, m in enumerate(pattern.finditer(text)):
            if k == nth:
                spans.append((m.start(), m.end()))
    keep = {}
    for n, (a, b) in enumerate(sorted(set(spans), reverse=True)):
        mark = chr(PLACEHOLDER + n)
        keep[mark] = text[a:b]
        text = text[:a] + mark + text[b:]
    out, hits = vocab.apply(text)
    for mark, original in keep.items():
        out = out.replace(mark, original)
    return out, hits
