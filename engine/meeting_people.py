"""人物頁的動作（第一輪 B，2026-11-23）：一個人改名字、忘記一個人、退一步。

- 改名字（rename_person）：記住的聲音那一筆（people.json）改名；這個名字出現在哪幾場（你確認或改過的、靠聲音認出的），
  那幾場的記錄也一起改（每一場走 meeting_review.rename，各自留退回快照）。新名字撞到另一位記住的人就回錯，不默默合併。
- 忘記（forget_person）：刪掉那個名字存的聲音特徵；已經寫好的記錄不改。
- 退一步（undo_person）：people.json 原封不動放回去；改名字時動過的場次逐場 undo（那一場在那之後又被改過或重新整理，
  就不動那一場、回報在 skipped 裡）。

快照放在資料目錄 voiceprints/undo/people/（0600），最多留 20 步。全本機、不叫模型。
"""
import hashlib
import json
import re
import time
from pathlib import Path

import meeting
import meeting_review
import meeting_voices

UNDO_KEEP = 20
SNAPSHOT = re.compile(r"^\d+\.json$")
MAX_NAME = 40


class PeopleError(meeting.RenameError):
    """做不成：訊息是給人看的一句話。"""


def _sha(raw):
    return hashlib.sha256(raw).hexdigest() if raw is not None else None


def _undo_dir(data_dir):
    return meeting_voices.voiceprint_dir(data_dir) / "undo" / "people"


def _snapshots(data_dir):
    d = _undo_dir(data_dir)
    if not d.is_dir():
        return []
    return sorted((p for p in d.iterdir() if SNAPSHOT.match(p.name) and p.is_file() and not p.is_symlink()), key=lambda p: int(p.stem))


def _same(a, b):
    return (a or "").strip().casefold() == (b or "").strip().casefold()


def _session_hits(meetings_dir, name, person_ids):
    """這個名字出現在哪幾場、是哪一位（只算你確認或改過的、靠聲音認出的；「我」不算）。"""
    hits = []
    root = Path(meetings_dir)
    if not root.is_dir():
        return hits
    for folder in sorted(p for p in root.iterdir() if p.is_dir() and not p.name.startswith(".")):
        info = meeting.read_json(folder / "speakers.json")
        if not isinstance(info, dict) or info.get("status") != "ok":
            continue
        for sp in info.get("speakers") or []:
            if not isinstance(sp, dict) or sp.get("is_me"):
                continue
            if sp.get("name_source") not in ("user", "remembered"):
                continue
            if _same(sp.get("name"), name) or (sp.get("person") and sp.get("person") in person_ids):
                hits.append((folder, sp["id"]))
                break
    return hits


def check_people_files(data_dir, names=(meeting_voices.PEOPLE_NAME,)):
    """動手前先確認記住的人那幾個檔讀得到、解析得了（沒有這個檔不算錯）；有一個不行就回錯、講哪個檔，什麼都不改。"""
    folder = meeting_voices.voiceprint_dir(data_dir)
    for name in names:
        if name == meeting_voices.PEOPLE_NAME:
            try:
                meeting_voices.check_people_file(data_dir)   # 同一套判斷（含版本不對），寫入那邊也用它擋
            except meeting_voices.PeopleFileError as exc:
                raise PeopleError(f"{exc}，這次什麼都沒改") from exc
            continue
        path = folder / name
        if not path.exists() and not path.is_symlink():
            continue
        try:
            data = json.loads(path.read_bytes().decode("utf-8"))
        except OSError as exc:
            raise PeopleError(f"記住的人的檔案 {name} 讀不到（{type(exc).__name__}），這次什麼都沒改")
        except ValueError:
            raise PeopleError(f"記住的人的檔案 {name} 壞了（不是完整的 JSON），這次什麼都沒改")
        if not isinstance(data, dict):
            raise PeopleError(f"記住的人的檔案 {name} 壞了（內容不對），這次什麼都沒改")


def _write_snapshot(data_dir, record):
    """寫一份退回快照，回傳路徑。舊的快照清不掉不算失敗（只是多留幾份）。"""
    path = _undo_dir(data_dir) / f"{time.time_ns()}.json"
    try:
        meeting_voices._private_write(path, record)
        with _quiet():   # 有新的一步了：「上一步過期清掉」的記號不再適用
            (_undo_dir(data_dir) / meeting_voices.EXPIRED_NAME).unlink(missing_ok=True)
    except BaseException:
        with _quiet():
            path.unlink(missing_ok=True)
        raise
    for old in _snapshots(data_dir)[:-UNDO_KEEP]:
        with _quiet():
            old.unlink(missing_ok=True)
    return path


class _quiet:
    def __enter__(self):
        return self

    def __exit__(self, kind, exc, tb):
        return kind is not None and issubclass(kind, OSError)


def _write_problem(exc):
    """寫檔失敗 → 給人看的原因（人物頁沒有「這場」）。"""
    if getattr(exc, "errno", None) == 28:
        return "磁碟滿了"
    if isinstance(exc, PermissionError):
        return "資料目錄不能寫入（唯讀或沒有權限）"
    if isinstance(exc, (IsADirectoryError, NotADirectoryError, FileExistsError)):
        return "退回紀錄或記住的人的檔案位置被別的檔案或資料夾占住了"
    return f"寫不進去（{type(exc).__name__}）"


def _failed(exc, left):
    """動作做不完、已經退回：left 是沒能放回去的東西（空的＝真的什麼都沒改）。"""
    why = exc if isinstance(exc, str) else _write_problem(exc)
    if not left:
        return PeopleError(f"{why}，這次什麼都沒改")
    return PeopleError(f"{why}；已經盡量放回原樣，但這些沒能放回去：{'、'.join(left)}")


def rename_person(data_dir, old, new):
    data_dir = Path(data_dir).expanduser()
    new = re.sub(r"\s+", " ", new or "").strip()
    old = (old or "").strip()
    if not new:
        raise PeopleError("名字不能是空的")
    if len(new) > MAX_NAME:
        raise PeopleError(f"名字太長了（最多 {MAX_NAME} 個字）")
    if _same(old, new):
        return {"renamed": old, "name": new, "sessions": 0, "changed": False}
    check_people_files(data_dir)
    people = meeting_voices.load_people(data_dir)
    mine = [p for p in people if _same(p["name"], old) and not p.get("me")]
    if any(_same(p["name"], new) for p in people if p not in mine):
        raise PeopleError(f"已經有一位記住的人叫「{new}」；如果是同一個人，請到那一場用「其實是另一位」合併")
    hits = _session_hits(data_dir / "meetings", old, {p["id"] for p in mine})
    if not mine and not hits:
        raise PeopleError(f"沒有叫「{old}」的人")
    for folder, speaker in hits:   # 先全部檢查一遍：有一場改不了就一場都不動
        clash = _name_clash(folder, speaker, new)
        if clash:
            meta = meeting.read_json(folder / "session.json")
            when = str((meta.get("started_local") if isinstance(meta, dict) else None) or folder.name)[:16]
            raise PeopleError(f"會議記錄裡已經有另一位叫「{new}」（{when} 那一次）；如果是同一個人，請到那一次的記錄用「其實是另一位」合併")
    before = meeting_voices.people_bytes(data_dir)
    done = []
    try:
        for folder, speaker in hits:
            meeting_review.rename(folder, speaker, new, data_dir=data_dir)
            last = meeting_review._undo_files(folder)
            done.append({"folder": str(folder), "snapshot": last[-1].name if last else None})
        if mine:
            raw = meeting_voices._read(meeting_voices.voiceprint_dir(data_dir) / meeting_voices.PEOPLE_NAME) or {}
            rows = raw.get("people") if isinstance(raw.get("people"), list) else []
            ids = {p["id"] for p in mine}
            for row in rows:
                if isinstance(row, dict) and (row.get("id") in ids or _same(row.get("name"), old)) and not row.get("me"):
                    row["name"] = new
            meeting_voices._save_people(data_dir, rows)
        _write_snapshot(data_dir, {"action": "rename_person", "name": old, "to": new,
                                   "before": None if before is None else before.decode("utf-8"),
                                   "after_sha": _sha(meeting_voices.people_bytes(data_dir)), "sessions": done})
    except BaseException as exc:
        # 做不完：已經改的場次退回去、記住的人放回原樣；放不回去的照實講
        left = []
        for row in reversed(done):
            try:
                meeting_review.undo(Path(row["folder"]), data_dir)
            except (meeting.RenameError, OSError):
                left.append(f"「{Path(row['folder']).name}」那一場的名字")
        try:
            if meeting_voices.people_bytes(data_dir) != before:
                meeting_voices.restore_people_bytes(data_dir, before)
        except OSError:
            left.append("記住的人（people.json）")
        if isinstance(exc, meeting.RenameError):
            if left:
                raise _failed(str(exc), left) from exc
            raise
        if isinstance(exc, OSError):
            raise _failed(exc, left) from exc
        raise
    return {"renamed": old, "name": new, "sessions": len(done), "changed": True}


def _name_clash(folder, speaker_id, name):
    info = meeting.read_json(Path(folder) / "speakers.json") or {}
    for sp in info.get("speakers") or []:
        if isinstance(sp, dict) and sp.get("id") != speaker_id and _same(sp.get("name"), name) \
                and sp.get("name_source") in ("my_name", "remembered", "user"):
            return True
    return False


def forget_person(data_dir, name):
    data_dir = Path(data_dir).expanduser()
    check_people_files(data_dir)
    before = meeting_voices.people_bytes(data_dir)
    try:
        removed = meeting_voices.forget(data_dir, name)
    except OSError as exc:
        raise _failed(exc, [] if meeting_voices.people_bytes(data_dir) == before else ["記住的人（people.json）"]) from exc
    if not removed:
        raise PeopleError(f"沒有記住「{name}」的聲音")
    try:
        _write_snapshot(data_dir, {"action": "forget_person", "name": name,
                                   "before": None if before is None else before.decode("utf-8"),
                                   "after_sha": _sha(meeting_voices.people_bytes(data_dir)), "sessions": []})
    except BaseException as exc:
        left = []
        try:
            meeting_voices.restore_people_bytes(data_dir, before)   # 退不回去的動作不做
        except OSError:
            left.append("記住的人（people.json）")
        if isinstance(exc, OSError):
            raise _failed(exc, left) from exc
        raise
    return {"forgot": name, "removed": removed}


def undo_person(data_dir):
    data_dir = Path(data_dir).expanduser()
    snaps = _snapshots(data_dir)
    if not snaps:
        if (_undo_dir(data_dir) / meeting_voices.EXPIRED_NAME).is_file():
            raise PeopleError("上一步已經超過 24 小時，退回紀錄（連同聲音特徵）已經刪掉，不能退回了")
        raise PeopleError("人物這邊沒有可以退回的動作")
    check_people_files(data_dir)
    last = snaps[-1]
    try:
        record = json.loads(last.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        record = None
    if not isinstance(record, dict) or (record.get("before") is not None and not isinstance(record.get("before"), str)):
        with _quiet():
            last.unlink(missing_ok=True)
        raise PeopleError("上一步的退回紀錄壞了，已經清掉；這一步不能自動退回")
    if _sha(meeting_voices.people_bytes(data_dir)) != record.get("after_sha"):
        with _quiet():
            last.unlink(missing_ok=True)
        raise PeopleError("記住的人在那之後又改過，這一步不能自動退回")
    # 先放回記住的人：放不回去就什麼都沒動；放回去了再逐場退回（退不回的那幾場照實列在 skipped）
    now = meeting_voices.people_bytes(data_dir)
    before = record.get("before")
    try:
        meeting_voices.restore_people_bytes(data_dir, None if before is None else before.encode("utf-8"))
    except OSError as exc:
        left = []
        try:
            if meeting_voices.people_bytes(data_dir) != now:
                meeting_voices.restore_people_bytes(data_dir, now)
        except OSError:
            left.append("記住的人（people.json）")
        raise _failed(exc, left) from exc
    skipped = []
    for row in reversed(record.get("sessions") or []):
        folder = Path(row.get("folder") or "")
        files = meeting_review._undo_files(folder) if folder.is_dir() else []
        if not files or files[-1].name != row.get("snapshot"):
            skipped.append(folder.name)
            continue
        try:
            meeting_review.undo(folder, data_dir)
        except (meeting.RenameError, OSError):
            skipped.append(folder.name)
    with _quiet():
        last.unlink(missing_ok=True)
    return {"undone": record.get("action"), "name": record.get("name"), "skipped": skipped}


def can_undo(data_dir):
    snaps = _snapshots(Path(data_dir).expanduser())
    if not snaps:
        return None
    try:
        record = json.loads(snaps[-1].read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(record, dict) or _sha(meeting_voices.people_bytes(Path(data_dir).expanduser())) != record.get("after_sha"):
        return None
    return {"action": record.get("action"), "name": record.get("name"), "to": record.get("to")}


def overview(data_dir):
    """人物頁要的：記住的人（名字、秒數、是不是我）、自己的聲音特徵在不在、人物這邊能不能退一步。"""
    data_dir = Path(data_dir).expanduser()
    check_people_files(data_dir, (meeting_voices.PEOPLE_NAME, meeting_voices.SELF_NAME))
    me = meeting_voices.load_self(data_dir)
    return {"people": meeting_voices.list_people(data_dir),
            "self_voice": {"known": me is not None, "seconds": (me or {}).get("seconds")},
            "undo": can_undo(data_dir)}


if __name__ == "__main__":   # pragma: no cover
    raise SystemExit("用 engine/meeting_names.py 的 rename-person／forget／undo-person／people")
