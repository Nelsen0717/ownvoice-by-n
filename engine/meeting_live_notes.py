"""會議錄音中，使用者在面板上做的動作：改標題、隨手記、在場的人、點名「現在講話的是…」、退回。

全部寫進 `<場次>/live/user.jsonl`，只會往後加，不改 session.json、title.json（錄音核心正在定期重寫 session.json）。
會後整理開始時由 meeting_live_fold 收進正式檔。

每行一筆事件：{"v": 1, "seq": 遞增, "kind": …, "at": 寫入時間, …}
  title          {"text"}                         改標題（最後一筆有效）
  note           {"id": "n1", "text", "host_ns", "wall"}   隨手記（時間取開始打字那一刻，由畫面給）
  note_remove    {"target": "n1"}
  person_add     {"id": "p1", "name"}             手動加人
  person_confirm {"name"}                         這位在場（是）
  person_dismiss {"name"}                         這位不在場（不是）
  mark           {"id": "m1", "who", "host_ns", "wall"}   現在講話的是 who（「我」或名字）；只記這一刻是誰，不記聲音
  undo           {"target": seq}                  退回那一筆（不刪舊的行）

寫入：`live/.user.lock` 的 flock 排隊；每筆寫完 fsync；上次當掉留下的半截行先補換行再寫。
讀取：最後一行半截就略過；從頭讀一遍就得到現在的狀態。
"""
import fcntl
import json
import math
import os
import re
import time
import unicodedata
from datetime import datetime
from pathlib import Path

import meeting_asr

VERSION = 1
TITLE_MAX = 80
NOTE_MAX = 500
NAME_MAX = 40
ME = "我"
UNDOABLE = ("title", "note", "note_remove", "person_add", "person_confirm", "person_dismiss", "mark")


class LiveNotesError(Exception):
    """給畫面直接顯示的一句話。"""


def user_path(folder):
    return meeting_asr.live_dir(folder) / "user.jsonl"


# ---------------------------------------------------------------- 讀

def read_events(folder):
    """所有完整的事件（半截行、壞行略過）。"""
    try:
        raw = user_path(folder).read_bytes()
    except OSError:
        return []
    out = []
    for line in raw.split(b"\n"):
        if not line.strip():
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if isinstance(row, dict) and isinstance(row.get("seq"), int) and isinstance(row.get("kind"), str):
            out.append(row)
    return out


def _clock(wall):
    try:
        return datetime.fromtimestamp(float(wall)).strftime("%H:%M:%S")
    except (TypeError, ValueError, OverflowError, OSError):
        return None


def _str(e, key):
    value = e.get(key)
    return value if isinstance(value, str) and value.strip() else None


def _wall(value):
    """讀回來的牆上時間：要是有限、合理範圍內的數字，不然當成沒有（輸出永遠是標準 JSON）。"""
    return float(value) if _is_number(value) and WALL_MIN <= value <= WALL_MAX else None


def _host_ns(value):
    return int(value) if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= HOST_NS_MAX else None


def _is_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _usable(e):
    """這一筆的欄位齊不齊、型別對不對；不對就整筆跳過（其餘照常）。"""
    kind = e["kind"]
    if kind == "title":
        return _str(e, "text") is not None
    if kind == "note":
        return _str(e, "id") is not None and _str(e, "text") is not None
    if kind == "note_remove":
        return _str(e, "target") is not None
    if kind == "person_add":
        return _str(e, "name") is not None
    if kind in ("person_confirm", "person_dismiss"):
        return _str(e, "name") is not None
    if kind == "mark":
        return _str(e, "id") is not None and _str(e, "who") is not None
    if kind == "undo":
        return isinstance(e.get("target"), int) and not isinstance(e.get("target"), bool)
    return False


def usable_events(folder):
    """所有完整、欄位齊全、型別正確的事件（壞的那幾筆跳過）。"""
    return [e for e in read_events(folder) if _usable(e)]


def state(folder):
    """從頭讀一遍得到現在的狀態。壞行、缺欄位、型別不對的那一筆跳過，其餘照常。"""
    events = usable_events(folder)
    undone = {e["target"] for e in events if e["kind"] == "undo"}
    title = None
    notes = {}
    people = {}
    marks = []
    last = None
    for e in events:
        kind = e["kind"]
        if kind == "undo" or e["seq"] in undone:
            continue
        last = e
        if kind == "title":
            title = e["text"]
        elif kind == "note":
            wall = _wall(e.get("wall"))
            notes[e["id"]] = {"id": e["id"], "text": e["text"], "wall": wall, "host_ns": _host_ns(e.get("host_ns")),
                              "clock": _clock(wall)}
        elif kind == "note_remove":
            notes.pop(e["target"], None)
        elif kind == "person_add":
            people[e["name"]] = {"id": _str(e, "id"), "name": e["name"], "state": "present", "source": "added"}
        elif kind in ("person_confirm", "person_dismiss"):
            row = people.get(e["name"]) or {"id": None, "name": e["name"], "source": "app"}
            row["state"] = "present" if kind == "person_confirm" else "not_present"
            people[e["name"]] = row
        elif kind == "mark":
            wall = _wall(e.get("wall"))
            marks.append({"id": e["id"], "who": e["who"], "wall": wall, "host_ns": _host_ns(e.get("host_ns")), "clock": _clock(wall)})
    return {"title": title, "notes": list(notes.values()), "people": list(people.values()), "marks": marks,
            "undo": _undo_hint(last)}


def _undo_hint(e):
    if e is None:
        return None
    text = _str(e, "text") or _str(e, "name") or _str(e, "who") or _str(e, "target") or ""
    return {"kind": e["kind"], "text": text[:40]}


def current_title(folder):
    """錄音中使用者改過的標題；沒有就 None。"""
    return state(folder)["title"]


# ---------------------------------------------------------------- 寫

def _append(folder, build):
    """拿 flock、算 seq、往後加一筆、fsync。build(events) 回傳要加的事件（不含 v、seq、at）。"""
    live = meeting_asr.ensure_live_dir(folder)
    lock_path = live / ".user.lock"
    fd_lock = os.open(lock_path, os.O_RDWR | os.O_CREAT, meeting_asr.LIVE_FILE_MODE)
    try:
        fcntl.flock(fd_lock, fcntl.LOCK_EX)
        path = user_path(folder)
        try:
            raw = path.read_bytes()
        except FileNotFoundError:
            raw = b""
        events = read_events(folder)
        row = build(events)
        row = {"v": VERSION, "seq": max([e["seq"] for e in events] or [0]) + 1, **row,
               "at": datetime.now().isoformat(timespec="seconds")}
        data = (b"\n" if raw and not raw.endswith(b"\n") else b"") + (json.dumps(row, ensure_ascii=False) + "\n").encode("utf-8")
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, meeting_asr.LIVE_FILE_MODE)
        try:
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view):]
            os.fsync(fd)
        finally:
            os.close(fd)
        return row
    finally:
        fcntl.flock(fd_lock, fcntl.LOCK_UN)
        os.close(fd_lock)


BIDI = re.compile("[\u200e\u200f\u202a-\u202e\u2066-\u2069]")
# 零寬空白、字詞連接、BOM、蒙古文母音分隔：看不見又會讓兩個看起來一樣的名字變成不同的字串，剝掉。
# ZWJ（U+200D）、ZWNJ（U+200C）、變體選擇符不剝：表情符號與部分文字要靠它們組字。
INVISIBLE = re.compile("[\u200b\u2060\ufeff\u180e]")
# 會被當成換行的字元：CR、LF 之外，還有 VT、FF、NEL、行分隔 U+2028、段落分隔 U+2029
LINE_BREAKS = re.compile("\r\n|[\r\x0b\x0c\x85\u2028\u2029]")


def _clean_line(line):
    """一行文字：剝掉控制字元（ESC、BEL、NUL…）與文字方向控制字元，空白併成一個。"""
    line = INVISIBLE.sub("", BIDI.sub("", line))
    line = "".join(" " if ch == "\t" else ch for ch in line if ch == "\t" or unicodedata.category(ch) != "Cc")
    return " ".join(line.split())


def _text(value, limit, what, multiline=False):
    """使用者打的字。名字與標題只能一行（有換行回錯）；隨手記保留換行（\r\n 當一個換行，空行拿掉）。"""
    raw = str(value or "")
    lines = LINE_BREAKS.sub("\n", raw).split("\n")
    if len(lines) > 1 and not multiline and any(_clean_line(x) for x in lines[1:]) and _clean_line(lines[0]):
        raise LiveNotesError(f"{what}不能有換行")
    text = "\n".join(x for x in (_clean_line(x) for x in lines) if x) if multiline else " ".join(_clean_line(x) for x in lines).strip()
    if not text:
        raise LiveNotesError(f"{what}是空的")
    if len(text) > limit:
        raise LiveNotesError(f"{what}太長了（最多 {limit} 字）")
    return text


WALL_MIN = 946684800.0        # 2000-01-01：比這早的牆上時間不合理
WALL_MAX = 4102444800.0       # 2100-01-01
HOST_NS_MAX = 2 ** 63 - 1


def _parse(value, kind):
    """指令列給的是字串；看不懂就回 None（交給上面回「時間不對」）。"""
    if not isinstance(value, str):
        return value
    try:
        return kind(value.strip())
    except (ValueError, OverflowError):
        return None


def _when(host_ns, wall):
    """時間把關：--host-ns 要是 0 以上的 64 位元整數、--wall 要是 2000～2100 年之間的有限數字；不給就用收到指令的時間。"""
    if host_ns is not None:
        host_ns = _parse(host_ns, int)
        if _host_ns(host_ns) is None:
            raise LiveNotesError("時間（--host-ns）不對：要是 0 以上的整數奈秒")
    if wall is not None:
        wall = _parse(wall, float)
        if _wall(wall) is None:
            raise LiveNotesError("時間（--wall）不對：要是 2000 到 2100 年之間的秒數")
    return {"host_ns": int(host_ns) if host_ns is not None else time.monotonic_ns(),
            "wall": round(float(wall), 3) if wall is not None else round(time.time(), 3)}


def _next_id(events, kind, prefix):
    return f"{prefix}{sum(1 for e in events if e['kind'] == kind) + 1}"


def set_title(folder, title):
    text = _text(title, TITLE_MAX, "標題")
    _append(folder, lambda events: {"kind": "title", "text": text})
    return {"title": text, "changed": True}


def add_note(folder, text, host_ns=None, wall=None):
    body = _text(text, NOTE_MAX, "隨手記", multiline=True)
    when = _when(host_ns, wall)
    row = _append(folder, lambda events: {"kind": "note", "id": _next_id(events, "note", "n"), "text": body, **when})
    return {"note": {"id": row["id"], "clock": _clock(row["wall"])}}


def remove_note(folder, note_id):
    if not isinstance(note_id, str) or note_id not in {n["id"] for n in state(folder)["notes"]}:
        raise LiveNotesError(f"沒有這一條隨手記（{_clean_line(str(note_id))[:20]}）")   # 回給畫面的字也剝掉控制字元
    _append(folder, lambda events: {"kind": "note_remove", "target": note_id})
    return {"removed": note_id}


def add_person(folder, name):
    who = _text(name, NAME_MAX, "名字")
    row = _append(folder, lambda events: {"kind": "person_add", "id": _next_id(events, "person_add", "p"), "name": who})
    return {"person": {"id": row["id"], "name": who}}


def answer_person(folder, name, present):
    who = _text(name, NAME_MAX, "名字")
    _append(folder, lambda events: {"kind": "person_confirm" if present else "person_dismiss", "name": who})
    return {"person": {"name": who, "state": "present" if present else "not_present"}}


def mark(folder, who, host_ns=None, wall=None):
    name = _text(who, NAME_MAX, "名字")
    when = _when(host_ns, wall)
    row = _append(folder, lambda events: {"kind": "mark", "id": _next_id(events, "mark", "m"), "who": name, **when})
    return {"mark": {"id": row["id"], "who": name, "clock": _clock(row["wall"])}}


def undo(folder):
    """退回最近一筆還沒退回的動作（退回本身不能再退回）。"""
    def build(events):
        events = [e for e in events if _usable(e)]      # 壞的那幾筆不當成可退回的動作
        undone = {e["target"] for e in events if e["kind"] == "undo"}
        for e in reversed(events):
            if e["kind"] in UNDOABLE and e["seq"] not in undone:
                build.target = e
                return {"kind": "undo", "target": e["seq"]}
        raise LiveNotesError("沒有可以退回的動作")
    _append(folder, build)
    e = build.target
    return {"undone": e["kind"], "text": (_str(e, "text") or _str(e, "name") or _str(e, "who") or _str(e, "target") or "")[:40]}
