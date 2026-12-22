"""給 App 畫面用的入口：看這場有誰、名字從哪來、有哪些建議、聽哪一句確認；確認建議、改名、合併兩位、把一句改給別人、
套用寫法建議、退一步。

記錄上（三份 md、說話者的顯示名稱、重點與待辦前的標示）只會出現兩種名字：聲音比對認出來的（我、記住的人），
和使用者在這裡親手確認或改的。從對話猜的、聲音分不出是哪一位的、聽起來像「我的名字」的寫法，都只是 notes.json 裡的
suggestions，由 speakers 吐給畫面，按 confirm／apply-fix 才會變成真的。

全本機、不跑辨識也不叫模型。回傳的都是畫面要的欄位，不回逐字稿內容（建議的名字本身除外）。
- 每個會改檔的動作都拿這一場的整理鎖（跟會後整理同一把 .processing.lock）：整理中直接回錯，不會互相蓋掉。
- 做之前先存「改之前」的樣子，undo 一次退一步：這場的三個 JSON 存在 diarization/undo/；動到記住的聲音時，
  people.json 原本的位元組存在資料目錄的 voiceprints/undo/（0600），退回時原封不動放回去。
- 每份快照記著動作做完當下三個檔的指紋；之後這一場被重新整理（或檔案被別的方式改過），舊快照就作廢、不會蓋掉新結果。
"""
import contextlib
import fcntl
import hashlib
import json
import os
import re
import time
from pathlib import Path

import meeting
import meeting_speakers
import meeting_voices

UNDO_KEEP = 20
FILES = ("speakers.json", "transcript.json", "notes.json", "session.json", "edits.json", meeting.TITLE_FILE)
# session.json：改標題時一起存；edits.json：重新整理時暫存「使用者改過什麼」，整理完照著做回去就刪掉（2026-11-23）
EDITS = "edits.json"
DOCS = ("逐字稿.md", "重點.md", "會議記錄.md")
SNAPSHOT_NAME = re.compile(r"^\d+\.json$")
LISTEN_MIN_S, LISTEN_MAX_S, LISTEN_BEST_S = 1.5, 8.0, 4.0


class ReviewError(meeting.RenameError):
    """做不成：訊息是給人看的一句話。"""


# ---------------------------------------------------------------- 鎖

@contextlib.contextmanager
def session_lock(folder):
    """跟會後整理共用的場次鎖；拿不到（正在整理）就回錯。"""
    from meeting_process import acquire_folder_lock
    try:
        handle = acquire_folder_lock(folder, role="edit")
    except OSError as exc:
        raise ReviewError(write_error(exc)) from exc
    if handle is None:
        if _lock_role(folder) == "edit":
            raise ReviewError("這場有另一個修改正在存，請再試一次", code="busy")
        raise ReviewError("這場正在整理，等整理完再改", code="busy")
    try:
        yield
    finally:
        handle.close()


# ---------------------------------------------------------------- 動手前先確認讀得到

def require_session(folder):
    """這一場的資料夾要在；不在就回「找不到這一場」。"""
    folder = Path(folder)
    if not folder.is_dir():
        raise ReviewError(f"找不到這一場（{folder.name}）")
    if not os.access(folder, os.R_OK | os.X_OK):
        raise ReviewError("這場的資料夾讀不到（沒有權限），這次什麼都沒改")
    return folder


def broken_files(folder):
    """這場在、但讀不懂的 JSON 檔（只看的指令用：照樣回 ok，但列出來讓畫面講得出哪個檔壞了）。"""
    out = []
    for name in FILES:
        path = Path(folder) / name
        if not path.exists():
            continue
        try:
            if not isinstance(json.loads(path.read_text(encoding="utf-8")), dict):
                out.append(name)
        except (OSError, UnicodeDecodeError, ValueError):
            out.append(name)
    if meeting.TITLE_FILE not in out and meeting.title_record_problem(folder):
        out.append(meeting.TITLE_FILE)
    return out


def capabilities(folder, info=None, broken=None):
    """這一場在畫面上哪些操作現在能用；不能用的回一句原因（reason，同一句可以直接顯示）。"""
    kind = meeting.session_kind(folder)
    broken = broken_files(folder) if broken is None else broken
    has_speakers = isinstance(info, dict) and info.get("status") == "ok"
    named = kind in ("processed", "legacy") and has_speakers and not broken
    full = kind == "processed" and not broken
    can = {"set_title": kind in ("processed", "legacy", "unprocessed") and not broken,
           "rename": named, "merge": named, "move": named, "remember": named,
           "confirm": full and has_speakers, "apply_fix": full, "dismiss_suggestion": full, "check_action": full,
           "remove_action": full, "undo": True, "edit_line": full, "replace": full, "resummarize": full,
           "outline_remove": False, "outline_check": False}
    if full:
        import meeting_outline
        has = meeting_outline.status(folder, meeting.read_json(Path(folder) / "notes.json"))["state"] == "ok"
        can.update(outline_remove=has, outline_check=has)
    if broken:
        reason = f"這場的「{'、'.join(broken)}」壞了，請在原聲選單「重新整理」這一場"
    elif kind == "legacy":
        reason = meeting.OLD_SESSION + "（勾待辦、名字與寫法建議）"
    elif kind == "incomplete":
        reason = meeting.INCOMPLETE_SESSION
    elif kind == "unprocessed":
        reason = meeting.UNPROCESSED_SESSION
    elif not has_speakers:
        reason = "這場沒有分出說話者，名字相關的操作不能用"
    else:
        reason = None
    return {"kind": kind, "can": can, "reason": reason}


def check_files(folder, need=()):
    """會改資料的指令動手前：這場在的 JSON 檔都要讀得到、是完整的 JSON 物件（need 裡的還一定要在）。
    有一個不行就回錯、講是哪個檔，什麼都不改（不然會改了一半：notes 改了 md 沒重寫、md 掉光名字…）。"""
    folder = require_session(folder)
    for name in FILES:
        path = folder / name
        if not path.exists():
            if name in need:
                raise ReviewError(f"這場的「{name}」不見了，請在原聲選單「重新整理」這一場；這次什麼都沒改")
            continue
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
        except (OSError, UnicodeDecodeError) as exc:
            raise ReviewError(f"這場的「{name}」讀不到（{type(exc).__name__}），這次什麼都沒改") from exc
        except ValueError as exc:
            raise ReviewError(f"這場的「{name}」壞了（不是完整的 JSON），請在原聲選單「重新整理」這一場；這次什麼都沒改") from exc
        if not isinstance(data, dict):
            raise ReviewError(f"這場的「{name}」壞了（內容不對），請在原聲選單「重新整理」這一場；這次什麼都沒改")
    problem = meeting.title_record_problem(folder)
    if problem:   # 記標題是誰取的那個檔：重新整理也救不回來（不能猜使用者取過什麼），要使用者自己移走
        raise ReviewError(f"這場的「{meeting.TITLE_FILE}」{problem}，請把它移走再試；這次什麼都沒改")
    return folder


# ---------------------------------------------------------------- 看

def _suggestions(notes):
    return meeting.suggestions_of(notes)   # 壞掉的建議略過，不拖累別的指令


class Known:
    """現在記住的人（人物資料）：用來回答「這位的聲音現在認不認得」，不看整理當時的標記（忘記之後就不算認得）。"""

    def __init__(self, data_dir):
        rows = meeting_voices.load_people(data_dir) if data_dir is not None else []
        self.ids = {p.get("id") for p in rows if p.get("id")}
        self.names = {p["name"].strip().casefold() for p in rows if not p.get("me")}
        self.me = data_dir is not None and (meeting_voices.load_self(data_dir) is not None or any(p.get("me") for p in rows))

    def voice(self, sp):
        if sp.get("is_me"):
            return self.me
        if sp.get("person"):
            return sp["person"] in self.ids
        return bool(sp.get("name")) and sp["name"].strip().casefold() in self.names


def _data_dir_of(folder):
    return Path(folder).parent.parent   # <資料目錄>/meetings/<場次>


def _status(sp, suggested, known=None):
    """這一位的名字是怎麼來的（給畫面分顏色）：me／recognized（聲音認出、而且現在還記得這個人）／named（記錄上的名字是你確認或改的，
    或當時認出、但這個人後來被忘記了）／suggested／unknown。"""
    if sp.get("is_me"):
        return "me"
    source = sp.get("name_source") if sp.get("name") else None
    if source == "remembered":
        return "recognized" if known is None or known.voice(sp) else "named"
    if source == "user":
        return "named"
    return "suggested" if suggested else "unknown"


def listen_range(info, transcript, speaker_id):
    """這一位最好認的一句：沒被改過、長度 1.5–8 秒、跟分人結果重疊最多、長度最接近 4 秒。"""
    rows = [r for r in info.get("sentences") or [] if r.get("speaker") == speaker_id]
    if not rows:
        return None

    def score(r):
        dur = r["end"] - r["start"]
        return (LISTEN_MIN_S <= dur <= LISTEN_MAX_S, not r.get("was"), r.get("matched") is not None,
                round(r.get("overlap_share") or 0.0, 1), -abs(dur - LISTEN_BEST_S))
    best = max(rows, key=score)
    offset = float(((transcript or {}).get("tracks") or {}).get(best["track"], {}).get("offset") or 0.0)
    return {"track": best["track"], "start": best["start"], "end": best["end"],
            "file_start": round(max(0.0, best["start"] - offset), 2), "file_end": round(max(0.0, best["end"] - offset), 2)}


def speakers_view(folder, data_dir=None):
    """這場每一位：稱呼、名字怎麼來的、講多久、建議（名字、根據的行號與時間、哪一種）、聽哪一句確認；另外列寫法建議。"""
    folder = require_session(folder)
    _settle(folder)
    info = meeting.read_json(folder / "speakers.json")
    broken = broken_files(folder)
    import meeting_edits
    extra = {"broken": broken, **capabilities(folder, info, broken), **meeting_edits.stale_info(meeting.read_json(folder / "notes.json") or {}),
             "talk_hint": talk_hint(folder, info), "system_audio": _system_audio_view(folder),
             "outline_status": _outline_status(folder),
             "system_sounds": _system_sounds_view(folder)}
    if not isinstance(info, dict) or info.get("status") != "ok":
        info = info if isinstance(info, dict) else None
        status = "broken" if "speakers.json" in broken else (info or {}).get("status") or "none"
        # 欄位跟分出說話者的場次一樣齊（畫面作者實走：沒有 can_undo，App 重開之後「復原」按不了）；
        # 沒分人就沒有句子歸屬可言，sentences／moved_sentences 是 0
        return {"folder": folder.name, "status": status, "speakers": [], "fixes": [], "sentences": 0, "moved_sentences": 0,
                "can_undo": _can_undo_safe(folder), **extra}
    transcript = meeting.read_json(folder / "transcript.json")
    transcript = transcript if isinstance(transcript, dict) else {}
    sug = _suggestions(meeting.read_json(folder / "notes.json"))
    by_speaker = {g["speaker"]: g for g in sug.get("names") or [] if _open(g)}
    known = Known(data_dir if data_dir is not None else _data_dir_of(folder))
    removed = {g["name"] for g in meeting.removed_tracks(folder)}   # 錄音清掉的那條（0.9.17）沒有聲音可以聽：不給「聽這一句」
    out = []
    for sp in sorted(info.get("speakers") or [], key=lambda x: -x.get("seconds", 0)):
        g = by_speaker.get(sp["id"])
        row = {"id": sp["id"], "display": meeting_speakers.display_name(sp), "status": _status(sp, g, known), "voice_known": known.voice(sp),
               "name": sp.get("name") if sp.get("name_source") in meeting_speakers.NAME_SOURCES else None,
               "seconds": sp.get("seconds"), "share": sp.get("share"), "track": sp.get("track"),
               "can_remember": bool(sp.get("clusters")), "listen": listen_range(info, transcript, sp["id"])}
        if row["listen"] and row["listen"]["track"] in removed:
            row["listen"] = None
        if g:
            row["suggestion"] = {"id": g["id"], "kind": g["kind"], "names": g.get("names") or [g["name"]],
                                 "lines": g.get("lines") or [], "at": g.get("at") or [],
                                 "why": WHY.get(g["kind"], "從對話推測的"), "evidence": evidence(g, transcript)}
        out.append(row)
    fixes = [{"id": f["id"], "kind": f.get("kind") or "name", "heard": f["heard"], "name": f["name"], "start": f["start"], "end": f["end"],
              "applied": bool(f.get("applied")), "dismissed": bool(f.get("dismissed"))}
             for f in sug.get("fixes") or [] if not f.get("superseded")]   # 那一句被「改這句」整句改過：位置已經對不上，不再列
    return {"folder": folder.name, "status": "ok", "speakers": out, "fixes": fixes, "sentences": len(info.get("sentences") or []),
            "moved_sentences": sum(1 for r in info.get("sentences") or [] if r.get("was")), "can_undo": _can_undo(folder), **extra}


# 「這一場好像只有你在講，要不要改成一個人講？」（2026-11-28 驗收第 9 條）。只是畫面上的提示，使用者按了才改；
# 比 process.json 的 people.looks_like_talk 寬，讀的時候用資料夾裡已經有的檔現算（舊場次不用重新整理）。
# 門檻依他 11/24–11/26 的實測：電腦聲音有聲 6.6 秒／5,535 秒（0.12%，試講）、16.1 秒／4,409 秒（0.37%，試講）要出現；
# 11/26 公司會議（2.5 秒，但麥克風分出 4 位）不能出現。電腦那邊整場有聲不到 1% 而且不到 60 秒才算。
TALK_HINT_SHARE = 0.01
TALK_HINT_MAX_S = 60.0


def _outline_status(folder):
    """說定的事、誰說要做什麼、照議題（0.9.19）這一場有沒有：ok／old／failed／talk／none（讀的時候現算）。"""
    import meeting_outline
    try:
        return meeting_outline.status(folder, meeting.read_json(Path(folder) / "notes.json"))
    except (OSError, ValueError, TypeError, AttributeError):
        return {"state": "none", "why": None}


def _system_audio_view(folder):
    """電腦聲音那條清掉過沒有、現在在不在（讀的時候現算，0.9.17）；見 meeting_system_audio.view。"""
    import meeting_system_audio
    try:
        return meeting_system_audio.view(folder)
    except (OSError, ValueError, TypeError):
        return None


def _system_sounds_view(folder):
    """電腦聲音那條遮掉了幾次相同的提示音（0.9.18，process.json 的 system_sounds 原樣；之前整理的場次是 None）。"""
    import meeting_system_audio
    try:
        return meeting_system_audio.sounds_view(folder)
    except (OSError, ValueError, TypeError):
        return None


def talk_hint(folder, speakers=None):
    """{"show": bool, "why": 白話一句或 None}。show：種類還是會議、麥克風只分出一位、電腦那邊真的有聲的秒數很少。"""
    no = {"show": False, "why": None}
    folder = Path(folder)
    session = meeting.read_json(folder / "session.json")
    session = session if isinstance(session, dict) else {}
    process = meeting.read_json(folder / "process.json")
    process = process if isinstance(process, dict) else {}
    if session.get("kind") == "talk" or process.get("kind") == "talk":
        return no
    if not isinstance(speakers, dict) or speakers.get("status") != "ok":
        return no
    mic = [r for r in speakers.get("speakers") or [] if isinstance(r, dict) and r.get("track") != "system"]
    if len(mic) != 1:
        return no
    sound = meeting.system_sound_seconds(session)
    transcript = meeting.read_json(folder / "transcript.json")
    total = (transcript or {}).get("duration_seconds") if isinstance(transcript, dict) else None
    if not isinstance(total, (int, float)) or isinstance(total, bool) or total <= 0:
        total = session.get("seconds") if isinstance(session.get("seconds"), (int, float)) else None
    if sound is None or not total or sound >= TALK_HINT_MAX_S or sound / total >= TALK_HINT_SHARE:
        return no
    said = "整場沒有聲音" if sound < 0.5 else f"整場只有 {sound:.0f} 秒有聲音"
    return {"show": True, "why": f"電腦那邊{said}，麥克風只聽到一個人。"}


WHY = {"self": "他自己說了名字", "addressed": "有人這樣叫他", "confirmed": "有人問是不是這個名字，他回答是",
       "asked": "被問到名字時這樣回答", "voice": "聲音像記住的這幾位，分不出是哪一位",
       "marked": "你在會議中按了「現在講話的是這位」，但那時不只一位在講或名字對不起來", "present": "你在會議中說這幾位在場"}
EVIDENCE_CHARS = 40


def evidence(g, transcript):
    """名字建議根據的那幾句：[{line（第幾行）, start, end, text（那一句，最多 40 字）}]；聲音分不出是誰的建議沒有句子。"""
    segs = [s for s in (transcript or {}).get("segments") or [] if isinstance(s, dict) and not s.get("failed")]
    lines, spans = g.get("lines") or [], g.get("at") or []
    out = []
    for i, span in enumerate(spans):
        if not (isinstance(span, (list, tuple)) and len(span) == 2 and all(meeting._num(x) for x in span)):
            continue
        lo, hi = span
        text = "".join(str(s.get("text") or "") for s in segs if s["start"] < hi - 0.01 and s["end"] > lo + 0.01)
        text = re.sub(r"\s+", " ", text).strip()
        out.append({"line": lines[i] if i < len(lines) else None, "start": lo, "end": hi,
                    "text": text if len(text) <= EVIDENCE_CHARS else text[:EVIDENCE_CHARS - 1] + "…"})
    return out


def _open(g):
    """這個建議還在等使用者回答（沒確認、沒套用、沒按「不用」）。"""
    return not g.get("done") and not g.get("applied") and not g.get("dismissed")


STATUS_TEXT = {"recording": "錄音中", "processing": "整理中", "queued": "排隊等整理", "ready": "好了", "failed": "失敗", "too_short": "太短，沒有整理",
               "interrupted": "錄到一半中斷，等你決定要不要接著錄", "unreadable": "讀不到這一場"}


def _recording_folder(data_dir):
    """正在錄的那一場的資料夾（看 meeting-recording.lock，寫鎖的行程還在才算）；沒有就 None。"""
    lock = meeting.read_json(Path(data_dir) / "meeting-recording.lock")
    if not isinstance(lock, dict) or not isinstance(lock.get("directory"), str):
        return None
    pid = lock.get("pid")
    if isinstance(pid, int) and pid > 0:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return None
        except PermissionError:
            pass
    return Path(lock["directory"]).name


def _lock_role(folder):
    """鎖檔裡記的是誰（"edit"＝畫面上的改檔指令；其他＝會後整理）；讀不到回 None。只讀內容，不拿鎖。"""
    try:
        text = (Path(folder) / ".processing.lock").read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return None
    return "edit" if text.endswith(" edit") else ("process" if text else None)


def _processing_now(folder):
    """會後整理正拿著這場的鎖（只看、不拿：用共享鎖試一下馬上放掉，不改鎖檔內容）。拿著鎖的如果是畫面上的改檔指令
    （鎖檔內容是「行程編號 edit」），那只是有人在改這一場，不算整理中。"""
    path = Path(folder) / ".processing.lock"
    if not path.is_file():
        return False
    try:
        with open(path, "rb") as handle:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                # 拿著鎖的是畫面上的改檔指令（鎖檔寫著 edit）就不是整理中；讀不到內容（剛拿到鎖還沒寫完）當成整理中
                return not handle.read().decode("utf-8", "replace").strip().endswith(" edit")
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
    except OSError:
        return False
    return False


def _editing_now(folder):
    """有改檔指令正拿著這場的鎖（只看）。"""
    path = Path(folder) / ".processing.lock"
    if not path.is_file():
        return False
    try:
        with open(path, "rb") as handle:
            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                return handle.read().decode("utf-8", "replace").strip().endswith(" edit")
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)
    except OSError:
        return False
    return False


def session_status(folder, recording=None):
    """recording／processing／ready／failed／too_short／interrupted。依序看：正在錄 → 正在整理（整理鎖、App 排隊中）→
    App 記下的結果（失敗、太短、中斷）→ 有沒有會議記錄。"""
    folder = Path(folder)
    if recording and folder.name == recording:
        return "recording"
    if _processing_now(folder):
        return "processing"
    app = meeting.read_json(folder / "app-process.json")
    app = app.get("status") if isinstance(app, dict) else None
    if app in ("queued", "running"):
        return "processing"
    if app in ("failed", "too_short", "interrupted"):
        return app
    notes = meeting.read_json(folder / "notes.json")
    if isinstance(notes, dict) and notes and (folder / "會議記錄.md").is_file():
        return "ready"
    if (folder / "會議記錄.md").is_file():
        return "ready"   # 舊版整理的場次（沒有 notes.json）：記錄在，只是不能在畫面上改
    process = meeting.read_json(folder / "process.json")
    if isinstance(process, dict) and process and not process.get("done"):
        return "failed"
    return "processing"   # 錄好了、還沒輪到整理


def run_info(folder, status):
    """整理的這一輪：排隊中還是在跑、這一輪什麼時候開始、失敗的原因。給 sessions 每一列用。
    - queued：App 排了隊、整理行程還沒拿到鎖（status 仍是 processing，舊畫面不會壞）。
    - run_started：整理行程拿著鎖、而且 process.json 是這一輪的（state=running）才給；畫面算「已經整理多久」只看它，沒有就是剛要開始。
    - failure：status 是 failed 才給；{"reason","text"}，引擎判斷不出來的 reason 是 unknown。"""
    folder = Path(folder)
    process = meeting.read_json(folder / "process.json")
    process = process if isinstance(process, dict) else {}
    out = {"queued": False, "run_started": None, "failure": None}
    if status == "processing":
        running = _processing_now(folder)
        if running and process.get("state") == "running" and isinstance(process.get("started"), str):
            out["run_started"] = process["started"]
        if not running:
            app = meeting.read_json(folder / "app-process.json")
            out["queued"] = isinstance(app, dict) and app.get("status") == "queued"
    elif status == "failed":
        failure = process.get("failure") if process.get("state") == "failed" else None
        try:   # App 記下失敗的時間比引擎記的晚很多：那是 App 那一層的失敗（例如引擎根本沒開起來），引擎的原因是上一輪的、不能用
            app_at = (folder / "app-process.json").stat().st_mtime
        except OSError:
            app_at = None
        stale = isinstance(failure, dict) and app_at is not None and app_at > float(failure.get("at") or 0) + 120
        if isinstance(failure, dict) and failure.get("reason") in meeting.FAILURE_TEXT and not stale:
            out["failure"] = {"reason": failure["reason"], "text": meeting.FAILURE_TEXT[failure["reason"]]}
            if failure["reason"] == "bad_file" and failure.get("file") in FILES:
                out["failure"].update(file=failure["file"], text=f"這場的「{failure['file']}」壞了或是資料夾，整理寫不進去；把它移走後再按「重新整理一次」")
        else:
            out["failure"] = {"reason": "unknown", "text": meeting.FAILURE_TEXT["unknown"]}
    return out


def _wav_seconds(folder):
    """還沒整理的場次：從錄好的 wav 檔頭算長度（只讀檔頭，取最長的那一條）。"""
    import wave
    best = None
    for wav in Path(folder).glob("*.wav"):
        try:
            with wave.open(str(wav), "rb") as w:
                sec = w.getnframes() / float(w.getframerate() or 1)
        except (OSError, EOFError, wave.Error):
            continue
        best = sec if best is None else max(best, sec)
    return best


def _seconds(folder, notes, session):
    transcript = meeting.read_json(Path(folder) / "transcript.json")
    if isinstance(transcript, dict) and isinstance(transcript.get("duration_seconds"), (int, float)):
        return float(transcript["duration_seconds"])
    if isinstance(session.get("seconds"), (int, float)):
        return float(session["seconds"])
    return _wav_seconds(folder)


def _settle(folder):
    """整理行程中途不在了留下的殘局，讀清單時先收好（出錯不影響讀）：
    只重整重點 → meeting_resummarize.settle_interrupted；--redo-asr 的備份、電腦聲音刪到一半 → 拿一次鎖，acquire_folder_lock 拿到時就會處理。"""
    try:
        import meeting_resummarize
        meeting_resummarize.settle_interrupted(folder)
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    try:
        import meeting_process
        import meeting_system_audio   # 電腦聲音那條記著清掉、檔卻還在（刪到一半被砍）：一樣拿一次鎖補刪
        if (meeting_process.has_redo_leftover(folder) or meeting_system_audio.pending(folder)) \
                and not _processing_now(folder) and not _editing_now(folder):
            handle = meeting_process.acquire_folder_lock(folder, role="edit")
            if handle is not None:
                handle.close()
    except (OSError, ValueError, TypeError, AttributeError):
        pass


def _session_row(folder, recording, known=None):
    _settle(folder)
    notes = meeting.read_json(folder / "notes.json")
    notes = notes if isinstance(notes, dict) else {}
    session = meeting.read_json(folder / "session.json")
    session = session if isinstance(session, dict) else {}
    info = meeting.read_json(folder / "speakers.json")
    info = info if isinstance(info, dict) else None
    sug = _suggestions(notes)
    suggested = {g["speaker"] for g in sug.get("names") or [] if _open(g)}
    people = []
    if info and info.get("status") == "ok":
        people = [{"id": sp["id"], "display": meeting_speakers.display_name(sp), "status": _status(sp, sp["id"] in suggested, known),
                   "share": sp.get("share")} for sp in sorted(info.get("speakers") or [], key=lambda x: -x.get("seconds", 0))]
    status = session_status(folder, recording)
    run = run_info(folder, status)
    seconds = _seconds(folder, notes, session)
    started = session.get("started_local") or None
    # 還沒整理（或舊版整理、沒有 notes.json）的場次：標題與時間照整理時的規則從 session.json 算
    try:
        mine = meeting.user_title(folder, session)
    except meeting.TitleFileError:
        mine = ""   # 清單照樣列（標題照 notes.json 或預設）；改標題的指令會講是哪個檔壞了
    title = notes.get("title") or mine or (f"會議記錄 {started[:16]}" if started else None)
    title_source = notes.get("title_source") or ("user" if mine else "default")
    if status == "recording":
        # 錄音中在面板上改的標題（live/user.jsonl）；會後整理時才收進 title.json
        import meeting_live_notes
        try:
            live_title = meeting_live_notes.current_title(folder)
        except Exception:      # 錄音中的動作檔讀不懂：清單照樣出得來，標題用原本的
            live_title = None
        if isinstance(live_title, str) and live_title:
            title, title_source = live_title, "user"
    when = notes.get("when") or (started[:16] if started else None)
    pending = sum(1 for g in sug.get("names") or [] if _open(g)) + sum(1 for f in sug.get("fixes") or [] if _open(f))
    actions = [a for a in notes.get("actions") or [] if isinstance(a, dict)]
    return {"folder": folder.name, "title": title, "title_source": title_source, "started": started,
            "started_at": session.get("started_at") or None, "when": when,
            "seconds": round(seconds, 1) if seconds is not None else None,
            "length": meeting.human_length(seconds) if seconds is not None else None,
            "status": status, "status_text": STATUS_TEXT["queued" if run["queued"] else status], **run,
            "editing": _editing_now(folder), "processed": bool(notes) and not notes.get("only_user_notes"),
            "speakers_status": (info or {}).get("status") or "none",
            "people": people, "names": [p["display"] for p in people],
            "unknown": sum(1 for p in people if p["status"] in ("suggested", "unknown")),
            "needs_review": sum(1 for p in people if p["status"] in ("suggested", "unknown")),
            "pending_suggestions": pending, "actions": len(actions), "actions_done": sum(1 for a in actions if a.get("done") is True)}


FOLDER_TIME = re.compile(r"^(\d{4}-\d{2}-\d{2})_(\d{2})-?(\d{2})-?(\d{2})")


def _started_from_name(folder):
    """資料夾名稱推得出開始時間（2026-01-02_03-04-05 → 2026-01-02 03:04:05）就推，推不出回 None。"""
    m = FOLDER_TIME.match(Path(folder).name)
    return f"{m.group(1)} {m.group(2)}:{m.group(3)}:{m.group(4)}" if m else None


def _unreadable_row(folder, why):
    started = _started_from_name(folder)
    return {"folder": folder.name, "title": f"會議記錄 {started[:16]}" if started else None, "title_source": "default",
            "started": started, "started_at": None, "when": started[:16] if started else None, "seconds": None, "length": None,
            "status": "unreadable", "status_text": STATUS_TEXT["unreadable"], "error": why, "queued": False, "run_started": None,
            "failure": None, "editing": False, "processed": False,
            "speakers_status": "none", "people": [], "names": [], "unknown": 0, "needs_review": 0, "pending_suggestions": 0,
            "actions": 0, "actions_done": 0}


def list_sessions(meetings_dir):
    """所有場次（新的在前）：標題、開始時間、長度、狀態、說話者名字、還不認識幾位、幾條建議還沒處理。沒整理過的也列。
    某一場讀不到（沒有權限、檔案系統出錯）就把那一場列成 unreadable，其他場次照常回。只回畫面要的欄位，不回逐字稿內容。"""
    root = Path(meetings_dir).expanduser()
    if not root.is_dir():
        return []
    recording = _recording_folder(root.parent)
    known = Known(root.parent)
    rows = []
    for folder in sorted((p for p in root.iterdir() if p.is_dir() and not p.name.startswith(".")), reverse=True):
        if not os.access(folder, os.R_OK | os.X_OK):
            rows.append(_unreadable_row(folder, "這場的資料夾讀不到（沒有權限）"))
            continue
        try:
            rows.append(_session_row(folder, recording, known))
        except OSError as exc:
            rows.append(_unreadable_row(folder, f"這場的資料夾讀不到（{type(exc).__name__}）"))
    return rows


# ---------------------------------------------------------------- 退一步

def _undo_dir(folder):
    return Path(folder) / "diarization" / "undo"


def _undo_files(folder):
    """只認我們自己寫的快照（一般檔案、檔名是數字）；資料夾、別的檔一律略過。"""
    d = _undo_dir(folder)
    if not d.is_dir():
        return []
    return sorted((p for p in d.iterdir() if SNAPSHOT_NAME.match(p.name) and p.is_file() and not p.is_symlink()),
                  key=lambda p: int(p.stem))


def _capture(folder, data_dir=None):
    """動手前這場六個檔（三個 JSON、三份 md）與記住的人原本的位元組；做不完時原封不動放回去。"""
    folder = Path(folder)
    files = {}
    for name in FILES + DOCS:
        try:
            files[name] = (folder / name).read_bytes()
        except FileNotFoundError:
            files[name] = None
        except OSError:
            files[name] = UNREADABLE   # 讀不到（是資料夾、沒有權限）：我們也寫不進去，放回時不碰它
    people = meeting_voices.people_bytes(data_dir) if data_dir is not None else None
    return files, people


UNREADABLE = object()


TMP_SUFFIX = re.compile(r"\.\d+\.tmp$")


def write_error(exc):
    """寫檔失敗 → 給人看的一句話。"""
    if isinstance(exc, IsADirectoryError):
        # 換檔是先寫暫存檔再換過去：錯誤裡的檔名可能是暫存檔（重點.md.123.tmp），講原本那份的名字
        names = [Path(n).name for n in (exc.filename2, exc.filename) if n]
        name = TMP_SUFFIX.sub("", next((n for n in names if not TMP_SUFFIX.search(n)), names[0] if names else ""))
        return f"這場的「{name}」是一個資料夾，記錄寫不進去；請把它移走再試，這次什麼都沒改"
    if isinstance(exc, PermissionError):
        return "這場的資料夾不能寫入（唯讀或沒有權限），這次什麼都沒改"
    if getattr(exc, "errno", None) == 28:
        return "磁碟滿了，記錄寫不進去，這次什麼都沒改"
    return f"記錄寫不進去（{type(exc).__name__}），這次什麼都沒改"


def _rollback(folder, captured, data_dir=None):
    """放回動手前的樣子：只放回真的變了的檔（唯讀的資料夾裡沒變的檔不用寫）。放不回去的回傳檔名清單。"""
    files, people = captured
    failed = []
    for name, raw in files.items():
        if raw is UNREADABLE:
            continue
        path = Path(folder) / name
        try:
            now = path.read_bytes() if path.is_file() else None
        except OSError:
            now = UNREADABLE
        if now == raw:
            continue
        try:
            if raw is None:
                path.unlink(missing_ok=True)
            else:
                meeting.atomic_write_bytes(path, raw)
        except OSError:
            failed.append(name)
    if data_dir is not None:
        try:
            if meeting_voices.people_bytes(data_dir) != people:
                meeting_voices.restore_people_bytes(data_dir, people)
        except OSError:
            failed.append("people.json")
    return failed


def _fail(folder, captured, data_dir, exc):
    """動作做到一半失敗：放回原樣；寫檔的錯誤換成一句話（放不回去的檔也講清楚）。"""
    failed = _rollback(folder, captured, data_dir)
    if failed:
        raise ReviewError(f"記錄寫到一半失敗，而且有 {len(failed)} 個檔放不回原樣（{'、'.join(failed)}）；"
                          "請在原聲選單「重新整理」這一場") from exc
    if isinstance(exc, OSError):
        raise ReviewError(write_error(exc)) from exc


def _fingerprint(folder):
    h = hashlib.sha256()
    for name in FILES:
        if name in (EDITS, meeting.TITLE_FILE) and not (Path(folder) / name).exists():
            continue   # 沒有這兩個檔時指紋跟加這兩個檔之前一樣（升級前留下的退回快照照樣能用）
        try:
            h.update((Path(folder) / name).read_bytes())
        except OSError:
            h.update(b"-")
    return h.hexdigest()


def _sha(raw):
    return hashlib.sha256(raw).hexdigest() if raw is not None else None


def _drop_snapshot(folder, path, data_dir=None):
    try:
        record = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        record = {}
    if record.get("voices") and data_dir is not None:
        (meeting_voices.voiceprint_dir(data_dir) / "undo" / record["voices"]).unlink(missing_ok=True)
    path.unlink(missing_ok=True)


def _can_undo_safe(folder):
    """讀清單用：檔壞了算不出指紋就當不能復原（不讓 speakers 整個失敗）。"""
    try:
        return _can_undo(folder)
    except (OSError, ValueError, TypeError, AttributeError, KeyError):
        return False


def _can_undo(folder):
    files = _undo_files(folder)
    if not files:
        return False
    try:
        record = json.loads(files[-1].read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    return isinstance(record, dict) and record.get("after") == _fingerprint(folder)


_REPLAYING = []   # 重新整理時照著做回使用者的修改：整理本身已經拿著鎖、快照也已作廢，動作不再拿鎖、不留快照


@contextlib.contextmanager
def _action(folder, action, data_dir=None, touches_people=False, touches_terms=False):
    """一個會改檔的動作：拿鎖 → 存改之前的樣子 → 做 → 記下做完的指紋。做不成就不留快照。
    touches_terms：這個動作可能改資料目錄的 meeting-terms.json（replace --learn）：改之前的位元組也存進快照，退回時放回去。"""
    folder = Path(folder)
    if _REPLAYING:
        yield
        return
    with session_lock(folder):
        check_files(folder)
        with _held_action(folder, action, data_dir, touches_people, touches_terms):
            yield


@contextlib.contextmanager
def _held_action(folder, action, data_dir=None, touches_people=False, touches_terms=False, process_before=None):
    """同 _action，但呼叫的人已經拿著這場的鎖（只重整重點的背景行程用）。
    process_before：動手前 process.json 的原文（只重整重點用）；復原時把這個動作會改的欄位放回去，見 _undo_process。"""
    import meeting_vocab
    folder = Path(folder)
    if True:
        stamp = f"{time.time_ns()}"
        record = {"action": action, "files": {name: meeting.read_json(folder / name) for name in FILES}}
        before_people = meeting_voices.people_bytes(data_dir) if touches_people and data_dir is not None else None
        before_terms = meeting_vocab.raw_bytes(data_dir) if touches_terms and data_dir is not None else None
        captured = _capture(folder, data_dir)
        # 退回時每個檔（三個 JSON、session.json、三份 md）照原本的位元組放回去：舊場次的 md 還是舊寫法、
        # session.json 是錄音核心的排版，都不能因為退回就換成新寫法；本來沒有的檔（edits.json）退回時刪掉
        record["raw"], record["missing"] = {}, []
        if isinstance(process_before, str):
            record["process_before"] = process_before
        else:   # 改字、改名之後寫 md 出錯會把 process.json 的 outline 記成沒做成：復原時這一格跟著放回（0.9.19 第五輪）
            proc = meeting.read_json(folder / "process.json") if (folder / "process.json").is_file() else None
            if isinstance(proc, dict):
                record["process_outline"] = {"had": "outline" in proc, "value": proc.get("outline")}
        for name, raw in captured[0].items():
            if raw is None:
                record["missing"].append(name)
            elif isinstance(raw, bytes):
                with contextlib.suppress(UnicodeDecodeError):
                    record["raw"][name] = raw.decode("utf-8")
        try:
            yield
            # 退回快照也要寫得進去才算做完：寫不進去就整個動作退回（不留一個退不回去的動作）
            if touches_people and data_dir is not None:
                after_people = meeting_voices.people_bytes(data_dir)
                if after_people != before_people:
                    voice_name = f"{folder.name}-{stamp}.json"
                    meeting_voices._private_write(meeting_voices.voiceprint_dir(data_dir) / "undo" / voice_name,
                                                  {"before": None if before_people is None else before_people.decode("utf-8"),
                                                   "after_sha": _sha(after_people)})
                    record["voices"] = voice_name
            if touches_terms and data_dir is not None:
                after_terms = meeting_vocab.raw_bytes(data_dir)
                if after_terms != before_terms:
                    import base64
                    record["terms"] = {"before": None if before_terms is None else base64.b64encode(before_terms).decode("ascii"),
                                       "after_sha": _sha(after_terms), "data_dir": str(Path(data_dir).expanduser())}
            record["after"] = _fingerprint(folder)
            meeting_voices._private_write(_undo_dir(folder) / f"{stamp}.json", record)
        except BaseException as exc:
            if record.get("voices"):
                (meeting_voices.voiceprint_dir(data_dir) / "undo" / record["voices"]).unlink(missing_ok=True)
            if touches_terms and data_dir is not None and meeting_vocab.raw_bytes(data_dir) != before_terms:
                with contextlib.suppress(Exception):
                    meeting_vocab.restore_bytes(data_dir, before_terms)   # 學起來那一步也一起退
            _fail(folder, captured, data_dir, exc)   # 做不完：一個檔都不改（含記住的人），也不留快照
            raise
        for old in _undo_files(folder)[:-UNDO_KEEP]:
            _drop_snapshot(folder, old, data_dir)


def _read_bytes(path):
    try:
        return Path(path).read_bytes()
    except OSError:
        return None


def _parses_to(text, data):
    try:
        return json.loads(text) == data
    except ValueError:
        return False


def invalidate(folder, data_dir=None):
    """這一場重新整理過：舊的退回快照全部作廢。"""
    for path in _undo_files(folder):
        _drop_snapshot(folder, path, data_dir)


def undo(folder, data_dir=None):
    """退一步：這場的三個檔換回上一個動作之前的樣子；那個動作改過記住的聲音，people.json 原封不動放回去。
    這一場在那之後被重新整理或改過，舊快照作廢、回錯，不蓋掉新結果。"""
    folder = require_session(folder)
    with session_lock(folder):
        check_files(folder)   # 檔案壞了先講，不要因為指紋對不上就把退回紀錄作廢
        files = _undo_files(folder)
        if not files:
            raise ReviewError("這場沒有可以退回的動作")
        last = files[-1]
        try:
            record = json.loads(last.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            record = None
        if not isinstance(record, dict) or not isinstance(record.get("files"), dict):
            _drop_snapshot(folder, last, data_dir)
            raise ReviewError("上一步的退回紀錄壞了，已經清掉；這一步不能自動退回")
        if record.get("after") != _fingerprint(folder):
            invalidate(folder, data_dir)
            raise ReviewError("這場在那之後重新整理或改過了，舊的退回已經作廢")
        voice_path, before = None, None
        if record.get("voices"):
            if data_dir is None:
                raise ReviewError("這一步改過記住的聲音，退回需要資料目錄")
            if not isinstance(record["voices"], str) or "/" in record["voices"] or ".." in record["voices"]:
                raise ReviewError("上一步的退回紀錄壞了；這一步不能自動退回")
            voice_path = meeting_voices.voiceprint_dir(data_dir) / "undo" / record["voices"]
            if not voice_path.is_file():
                _drop_snapshot(folder, last, data_dir)
                raise ReviewError("上一步改過記住的聲音，已經超過 24 小時，那一步的退回紀錄（連同聲音特徵）已經刪掉，不能退回了")
            saved = meeting_voices._read(voice_path) or {}
            if _sha(meeting_voices.people_bytes(data_dir)) != saved.get("after_sha"):
                raise ReviewError("記住的人在那之後又改過，這一步不能自動退回（請用 forget 或再記一次）")
            before = saved.get("before")
            if before is not None and not isinstance(before, str):
                raise ReviewError("上一步的退回紀錄壞了；這一步不能自動退回")
        restore = {name: data for name, data in record["files"].items() if name in FILES and data is not None}
        if any(not isinstance(data, dict) for data in restore.values()):
            raise ReviewError("上一步的退回紀錄壞了；這一步不能自動退回")
        raw_saved = record.get("raw") if isinstance(record.get("raw"), dict) else {}
        if any(isinstance(raw_saved.get(n), str) and not _parses_to(raw_saved[n], d) for n, d in restore.items()):
            raise ReviewError("上一步的退回紀錄前後對不上（壞了）；這一步不能自動退回")
        captured = _capture(folder, data_dir)
        try:
            if voice_path is not None:
                meeting_voices.restore_people_bytes(data_dir, None if before is None else before.encode("utf-8"))
            raw = record.get("raw") if isinstance(record.get("raw"), dict) else {}
            for name, data in restore.items():
                text = raw.get(name)
                if isinstance(text, str) and _parses_to(text, data):
                    if _read_bytes(folder / name) != text.encode("utf-8"):
                        meeting.atomic_write_bytes(folder / name, text.encode("utf-8"))
                elif meeting.read_json(folder / name) != data:   # 沒變的檔不重寫
                    meeting.write_json(folder / name, data)
            for name in record.get("missing") or []:
                if name in FILES:
                    (folder / name).unlink(missing_ok=True)   # 動作之前沒有這個檔（edits.json、升級前場次的 title.json…）：退回後也沒有
            if all(isinstance(raw.get(d), str) for d in DOCS):
                for d in DOCS:
                    if _read_bytes(folder / d) != raw[d].encode("utf-8"):
                        meeting.atomic_write_bytes(folder / d, raw[d].encode("utf-8"))
            else:
                _rerender_if_processed(folder)   # 舊的快照沒存 md：照 JSON 重寫
        except BaseException as exc:
            _fail(folder, captured, data_dir, exc)   # 退不完整：放回原樣、快照留著
            raise
        if voice_path is not None:
            voice_path.unlink(missing_ok=True)
        terms_note = _undo_terms(record, data_dir)
        _undo_process(folder, record)
        _undo_process_outline(folder, record)
        last.unlink()
        return {"undone": record.get("action"), **terms_note}


# 只重整重點會改的 process.json 欄位：復原時照按下去之前放回（按之前沒有的就拿掉）；其他欄位（例如之後才寫的
# system_audio）留著。沒有別的欄位變過就整份照原本的位元組放回。
RESUMMARIZE_FIELDS = ("kind", "resummarize", "summary", "steps", "models", "started", "finished", "pid", "state", "done",
                      "log_offset", "peak_rss_mb", "total_seconds", "failure", "outline")


def _undo_process(folder, record):
    text = record.get("process_before")
    if not isinstance(text, str):
        return
    try:
        before = json.loads(text)
    except ValueError:
        return
    now = meeting.read_json(Path(folder) / "process.json")
    if not isinstance(before, dict) or not isinstance(now, dict):
        return
    back = {k: v for k, v in now.items() if k not in RESUMMARIZE_FIELDS}
    back.update({k: before[k] for k in RESUMMARIZE_FIELDS if k in before})
    with contextlib.suppress(OSError):
        if back == before:
            if _read_bytes(Path(folder) / "process.json") != text.encode("utf-8"):
                meeting.atomic_write_bytes(Path(folder) / "process.json", text.encode("utf-8"))
        else:
            meeting.write_json(Path(folder) / "process.json", back)


def _undo_process_outline(folder, record):
    """process.json 的 outline 那一格放回動作之前的樣子（只在這一格真的變了的時候寫）。"""
    saved = record.get("process_outline")
    if not isinstance(saved, dict) or "process_before" in record:
        return
    path = Path(folder) / "process.json"
    now = meeting.read_json(path) if path.is_file() else None
    if not isinstance(now, dict):
        return
    if saved.get("had"):
        if now.get("outline") == saved.get("value"):
            return
        now["outline"] = saved.get("value")
    elif "outline" in now:
        del now["outline"]
    else:
        return
    with contextlib.suppress(OSError):
        meeting.write_json(path, now)


def _undo_terms(record, data_dir):
    """這一步有「學起來」（改了 meeting-terms.json）：檔案從那之後沒被別的動作改過，就放回原本的位元組；
    被改過（例如在用詞管理又加了詞）就不蓋掉，回 terms_kept 讓畫面講一聲。"""
    import base64
    import meeting_vocab
    saved = record.get("terms")
    if not isinstance(saved, dict):
        return {}
    root = data_dir if data_dir is not None else saved.get("data_dir")
    if not root:
        return {"terms_kept": True}
    try:
        if _sha(meeting_vocab.raw_bytes(root)) != saved.get("after_sha"):
            return {"terms_kept": True}
        before = saved.get("before")
        meeting_vocab.restore_bytes(root, None if before is None else base64.b64decode(before))
    except (OSError, ValueError, meeting_vocab.TermsFileError):
        return {"terms_kept": True}
    return {"terms_restored": True}


# ---------------------------------------------------------------- 改

def _load(folder):
    """改說話者的動作要的三份：舊場次（沒有 notes.json）的 notes 是從 md 讀回來的（legacy_notes，只在記憶體裡）。"""
    folder = check_files(folder)
    info = meeting.read_json(folder / "speakers.json")
    transcript = meeting.read_json(folder / "transcript.json")
    if not isinstance(info, dict) or info.get("status") != "ok":
        raise ReviewError("這場沒有分出說話者")
    if not isinstance(transcript, dict) or not transcript:
        raise ReviewError(meeting.cannot_edit(folder))
    try:
        notes = meeting.notes_or_legacy(folder, info)
    except meeting.RenameError as exc:
        raise ReviewError(str(exc)) from exc
    return info, transcript, notes


def _need_notes(folder):
    """勾待辦、建議這類要 notes.json 的指令：舊場次回「重新整理一次之後才能用」。"""
    if meeting.session_kind(folder) != "processed":
        raise ReviewError(meeting.cannot_edit(folder))


def rename(folder, who, name, remember=False, data_dir=None, my_name=None, action="rename"):
    """改名字（可順便記住聲音）。撞到這場另一位已經有的名字會回錯，請改用 merge。可以 undo。"""
    with _action(folder, action, data_dir, touches_people=remember):
        done = meeting.rename_speaker(folder, who, name, remember=remember, data_dir=data_dir, my_name=my_name)
        _mark_suggestion_done(folder, done["speaker"])
    return done


def confirm(folder, who, data_dir, name=None):
    """把一個建議變成真的：定下名字（不再是建議）、記住這個人的聲音（這場有存聲音特徵的話）。
    聲音分不出是 A 或 B 的建議要給 name（其中一個）。可以 undo。舊場次沒有建議：改用 rename --remember。"""
    check_files(folder)
    _need_notes(folder)
    info, _, notes = _load(folder)
    sp = meeting.find_speaker(info, who)
    g = next((x for x in _suggestions(notes).get("names") or [] if x["speaker"] == sp["id"] and not x.get("done")), None)
    if not g:
        raise ReviewError("這位沒有名字建議，請直接改名字")
    choices = g.get("names") or [g["name"]]
    if name is None:
        if len(choices) != 1:
            raise ReviewError("這位可能是：" + "、".join(choices) + "，請選一個")
        name = choices[0]
    return rename(folder, sp["id"], name, remember=bool(sp.get("clusters")), data_dir=data_dir, action="confirm")


def _mark_suggestion_done(folder, speaker_id):
    path = Path(folder) / "notes.json"
    notes = meeting.read_json(path)
    if not isinstance(notes, dict) or not notes:
        return
    changed = False
    for g in _suggestions(notes).get("names") or []:
        if g["speaker"] == speaker_id and not g.get("done"):
            g["done"] = True
            changed = True
    if changed:
        meeting.write_json(path, notes)


def _recount(info):
    seconds = {}
    for row in info.get("sentences") or []:
        seconds[row["speaker"]] = seconds.get(row["speaker"], 0.0) + max(0.0, row["end"] - row["start"])
    total = sum(seconds.values()) or 1.0
    for sp in info["speakers"]:
        sp["seconds"] = round(seconds.get(sp["id"], 0.0), 1)
        sp["share"] = round(seconds.get(sp["id"], 0.0) / total, 3)


def reattribute(notes, segments):
    """重點與待辦前的標示，用存下來的根據行（時間與哪條聲音）重算：那幾行現在都是同一位就標他，混到別人就不標。不叫模型。
    原本就沒標人的不動（那是整理時判斷不該標的）。回傳改了幾處。"""
    changed = 0

    def who_said(src):
        found = set()
        for start, end, source in src:
            for s in segments:
                if s.get("failed") or not s.get("speaker") or (source and s.get("source") != source):
                    continue
                if s["start"] < end - 0.01 and s["end"] > start + 0.01:
                    found.add(s["speaker"])
        return found.pop() if len(found) == 1 else None

    rows = [p for sec in notes.get("sections") or [] for p in sec.get("points") or []] + list(notes.get("actions") or [])
    for row in rows:
        if not row.get("src") or not row.get("speaker"):
            continue
        new = who_said(row["src"])
        if new != row["speaker"]:
            row["speaker"] = new
            if new is None:
                row.pop("src", None)
            changed += 1
    return changed


def _rebuild(folder, info, transcript, notes):
    segs = transcript.get("segments") or []
    transcript["paragraphs"] = [{k: v for k, v in p.items() if k != "parts"} for p in meeting.build_paragraphs(segs)]
    _recount(info)
    reattribute(notes, segs)
    meeting.write_json(Path(folder) / "transcript.json", transcript)
    meeting.write_json(Path(folder) / "speakers.json", info)
    if not notes.get("legacy"):
        meeting.write_json(Path(folder) / "notes.json", notes)
    meeting.render_with(folder, notes, transcript, info)


def move_sentence(folder, at_seconds, to_who, source=None):
    """把蓋到 at_seconds 的那一句改給另一位（同一條聲音上的人）。段落重組、比例重算、重點與待辦的標示用根據行重算、
    三份 md 重寫；可以 undo。source：只找這條聲音上的句子（重新整理後做回去時用）。"""
    folder = Path(folder)
    info, transcript, notes = _load(folder)
    target = meeting.find_speaker(info, to_who)
    segs = transcript.get("segments") or []
    hits = [s for s in segs if not s.get("failed") and s.get("speaker") and s["start"] <= at_seconds < s["end"]
            and (source is None or s.get("source") == source)]
    if not hits:
        raise ReviewError("這個時間點沒有一句話")
    seg = min(hits, key=lambda s: s["end"] - s["start"])
    if seg["speaker"] == target["id"]:
        raise ReviewError("這一句本來就是這一位的")
    if target.get("track") != seg["source"]:
        raise ReviewError("這一位不在這一句的那條聲音上（麥克風和電腦聲音的人不能互換）")
    with _action(folder, "move"):
        was = seg["speaker"]
        seg["speaker"] = target["id"]
        for row in info.get("sentences") or []:
            if row["start"] == seg["start"] and row["end"] == seg["end"] and row.get("track") == seg["source"]:
                row.setdefault("was", was)
                row.update(speaker=target["id"], label=target["label"], moved_by="user")
        _rebuild(folder, info, transcript, notes)
    return {"moved": [seg["start"], seg["end"]], "from": was, "to": target["id"]}


def merge(folder, from_who, into_who):
    """把一整位說話者併到另一位（同一個人被分成兩位，例如拉高嗓門的那一段）。他的句子全部改給另一位、聲音群一起併過去、
    比例重算、沒名字的人重新編號、重點與待辦的標示跟著改；可以 undo。"""
    folder = Path(folder)
    info, transcript, notes = _load(folder)
    src, dst = meeting.find_speaker(info, from_who), meeting.find_speaker(info, into_who)
    if src["id"] == dst["id"]:
        raise ReviewError("是同一位，不用合併")
    if src.get("track") != dst.get("track"):
        raise ReviewError("兩位不在同一條聲音上（麥克風和電腦聲音的說話者不能合併）")
    if src.get("is_me"):
        raise ReviewError("「我」不能併到別人身上；請反過來把那一位併進「我」")
    with _action(folder, "merge"):
        for s in transcript.get("segments") or []:
            if s.get("speaker") == src["id"]:
                s["speaker"] = dst["id"]
        for row in info.get("sentences") or []:
            if row.get("speaker") == src["id"]:
                row.setdefault("was", src["id"])
                row.update(speaker=dst["id"], label=dst["label"], merged_by="user")
        for row in [p for sec in notes.get("sections") or [] for p in sec.get("points") or []] + list(notes.get("actions") or []):
            if row.get("speaker") == src["id"]:
                row["speaker"] = dst["id"]
        dst["clusters"] = list(dict.fromkeys((dst.get("clusters") or []) + (src.get("clusters") or [])))
        dst.setdefault("merged_from", []).append(src["id"])
        info["speakers"] = [sp for sp in info["speakers"] if sp["id"] != src["id"]]
        for g in _suggestions(notes).get("names") or []:
            if g["speaker"] == src["id"]:
                g["done"] = True
        # 沒名字的人照第一次開口的時間重新編號（不會出現「說話人 2」卻沒有「說話人 1」）
        first = {}
        for row in sorted(info.get("sentences") or [], key=lambda r: r["start"]):
            first.setdefault(row["speaker"], row["start"])
        n = 0
        for sp in sorted(info["speakers"], key=lambda x: first.get(x["id"], 1e18)):
            if sp.get("is_me") or sp["id"].endswith(":all"):
                continue
            n += 1
            sp["label"] = f"{meeting_speakers.SPEAKER_WORD} {n}"
        labels = {sp["id"]: sp["label"] for sp in info["speakers"]}
        info["labels"] = labels
        for row in info.get("sentences") or []:
            row["label"] = labels.get(row["speaker"])
        if isinstance(transcript.get("speakers"), dict):
            transcript["speakers"]["labels"] = labels
        _rebuild(folder, info, transcript, notes)
    return {"merged": src["id"], "into": dst["id"], "label": dst["label"]}


def apply_fix(folder, fix_id):
    """套用一個寫法建議（只改那一句的那一個位置）；可以 undo。"""
    check_files(folder)
    _need_notes(folder)
    with _action(folder, "apply_fix"):
        return meeting.apply_fix(folder, fix_id)


def restore_fix(folder, fix_id_or_heard):
    """把套用過的寫法放回原本聽到的樣子（同一句、同一個位置）；可以 undo。可以給建議編號或聽到的寫法。"""
    folder = check_files(folder)
    _need_notes(folder)
    notes = meeting.read_json(Path(folder) / "notes.json")
    key = (fix_id_or_heard or "").strip().casefold()
    hit = [f for f in _suggestions(notes).get("fixes") or [] if f.get("applied") and key in (f["id"].casefold(), f["heard"].casefold())]
    if not hit:
        raise ReviewError(f"這場沒有套用過「{fix_id_or_heard}」")
    with _action(folder, "restore_fix"):
        return meeting.unapply_fix(folder, hit[0]["id"])


# ---------------------------------------------------------------- 標題、待辦、不用

MAX_TITLE = 80


def _unchanged_since(folder, name, seen):
    """拿到鎖之後再讀一次：跟動手前看到的不一樣（剛好被整理或另一個指令改掉）就不動，免得拿舊內容蓋掉新的。"""
    if meeting.read_json(Path(folder) / name) != seen:
        raise ReviewError("這場剛剛被改過，請再試一次")


def _rerender_if_processed(folder):
    """整理過的場次（含舊場次）重寫三份 md；還沒整理的不用。"""
    if meeting.session_kind(folder) in ("processed", "legacy"):
        meeting.rerender(folder)


def set_title(folder, title, recording=None):
    """改這場的標題：title.json（引擎自己記的「誰取的」）、session.json、notes.json、transcript.json、兩份有標題的 md 一起改；可以 undo。
    空白、或跟預設（「會議記錄 日期 時間」）一模一樣：當成清掉自己取的標題，回到整理時自動取的、沒有就是預設。
    錄音中不改（錄音核心會一直改寫 session.json）。"""
    folder = check_files(folder, need=("session.json",))
    title = re.sub(r"\s+", " ", title or "").strip()
    if len(title) > MAX_TITLE:
        raise ReviewError(f"標題太長了（最多 {MAX_TITLE} 個字）")
    if not (folder / "session.json").is_file():
        raise ReviewError("找不到這場的 session.json，不像是一場會議錄音")
    if recording and folder.name == recording:
        raise ReviewError("這場還在錄音，等錄完再改標題")
    session = meeting.read_json(folder / "session.json")
    if not isinstance(session, dict):
        raise ReviewError("這場的 session.json 壞了，標題沒有改")
    kind = meeting.session_kind(folder)
    if kind == "incomplete":
        raise ReviewError(meeting.INCOMPLETE_SESSION.replace("之後才能用", "之後才能改標題") + "（少了 transcript.json 或 notes.json）；這次什麼都沒改")
    if kind == "legacy":
        try:
            meeting.notes_or_legacy(folder)   # 舊場次的 md 讀不懂就不改，免得 md 改壞
        except meeting.RenameError as exc:
            raise ReviewError(str(exc)) from exc
    record = meeting.read_title_record(folder) or {"user": meeting.user_title(folder, session) or None, "auto": None}
    if record["auto"] is None:
        notes = meeting.read_json(folder / "notes.json")
        if isinstance(notes, dict) and notes.get("title_source") == "auto" and isinstance(notes.get("title"), str):
            record["auto"] = notes["title"]
    default = meeting.default_title(folder, session)
    clear = not title or title == default
    shown = (record["auto"] or default) if clear else title
    source = ("auto" if record["auto"] else "default") if clear else "user"
    if (clear and record["user"] is None) or (not clear and record["user"] == title):
        # 本來就是這樣（本來就沒有自己取的、或同一個標題）：不寫檔、不多一步退回
        return {"title": shown if clear else title, "title_source": source, "cleared": False, "changed": False}
    seen = json.loads(json.dumps(session))
    with _action(folder, "set_title"):
        _unchanged_since(folder, "session.json", seen)
        meeting.write_title_record(folder, user=None if clear else title, auto=record["auto"])
        if clear:
            session = {k: v for k, v in session.items() if k not in ("title", "title_source")}
        else:
            session.update(title=title, title_source="user")   # 使用者取的：之後重新整理也不會被自動標題蓋掉
        meeting.write_json(folder / "session.json", session)
        for name in ("notes.json", "transcript.json"):
            data = meeting.read_json(folder / name)
            if isinstance(data, dict) and data:
                data["title"] = shown
                if name == "notes.json":
                    data["title_source"] = source
                meeting.write_json(folder / name, data)
        _rerender_if_processed(folder)
    return {"title": shown, "title_source": source, "cleared": clear, "changed": True}


def check_action(folder, number, done):
    """勾待辦（number 從 1 開始，跟記錄上的順序一樣）：存在 notes.json 的 actions[i].done，md 跟著改；可以 undo。"""
    folder = check_files(folder)
    _need_notes(folder)
    notes = meeting.read_json(folder / "notes.json")
    if not isinstance(notes, dict) or not notes:
        raise ReviewError(meeting.cannot_edit(folder))
    actions = notes.get("actions") if isinstance(notes.get("actions"), list) else []
    if not isinstance(number, int) or not 1 <= number <= len(actions) or not isinstance(actions[number - 1], dict):
        raise ReviewError(f"這場沒有第 {number} 條待辦（共 {len(actions)} 條）")
    if bool(actions[number - 1].get("done") is True) == bool(done):
        return {"action": number, "done": bool(done), "changed": False}
    seen = meeting.read_json(folder / "notes.json")
    with _action(folder, "check_action"):
        _unchanged_since(folder, "notes.json", seen)
        actions[number - 1]["done"] = bool(done)
        meeting.write_json(folder / "notes.json", notes)
        _rerender_if_processed(folder)
    return {"action": number, "done": bool(done), "changed": True}


def remove_action(folder, number):
    """「這不是待辦」：把第幾條（從 1 數）從待辦拿掉，文字記在 notes.json 的 removed_actions；重新整理後同一條（文字一樣）
    不會再冒出來。md 跟著改；可以 undo。"""
    folder = check_files(folder)
    _need_notes(folder)
    notes = meeting.read_json(folder / "notes.json")
    if not isinstance(notes, dict) or not notes:
        raise ReviewError(meeting.cannot_edit(folder))
    actions = notes.get("actions") if isinstance(notes.get("actions"), list) else []
    if not isinstance(number, int) or not 1 <= number <= len(actions) or not isinstance(actions[number - 1], dict):
        raise ReviewError(f"這場沒有第 {number} 條待辦（共 {len(actions)} 條）")
    seen = meeting.read_json(folder / "notes.json")
    with _action(folder, "remove_action"):
        _unchanged_since(folder, "notes.json", seen)
        gone = actions.pop(number - 1)
        import meeting_outline   # 議題底下「原本的點」記的待辦位置跟著改（0.9.19）
        meeting_outline.remap_actions(notes, number - 1)
        removed = notes.get("removed_actions") if isinstance(notes.get("removed_actions"), list) else []
        text = gone.get("text")
        if isinstance(text, str) and text not in removed:
            removed.append(text)
        notes["removed_actions"] = removed
        notes["actions"] = actions
        meeting.write_json(folder / "notes.json", notes)
        meeting.rerender(folder)
    return {"removed": number, "text": text, "actions": len(actions)}


def dismiss_suggestion(folder, suggestion_id):
    """使用者對一個建議按「不用」：名字建議（n1…）或寫法建議（f1…）標成 dismissed，之後不再問（重新整理這一場也記得）。可以 undo。"""
    folder = check_files(folder)
    _need_notes(folder)
    notes = meeting.read_json(folder / "notes.json")
    if not isinstance(notes, dict) or not notes:
        raise ReviewError("這場還沒整理好（或是舊版整理的），沒有建議")
    sug = _suggestions(notes)
    key = (suggestion_id or "").strip()
    hit = next((g for g in (sug.get("names") or []) + (sug.get("fixes") or []) if g["id"] == key), None)
    if hit is None:
        raise ReviewError(f"這場沒有「{suggestion_id}」這個建議")
    if hit.get("dismissed"):
        return {"dismissed": key, "changed": False}
    if hit.get("done") or hit.get("applied"):
        raise ReviewError("這個建議已經確認或套用了；要反悔請用 undo 或 restore-name")
    seen = meeting.read_json(folder / "notes.json")
    with _action(folder, "dismiss_suggestion"):
        _unchanged_since(folder, "notes.json", seen)
        hit["dismissed"] = True
        meeting.write_json(folder / "notes.json", notes)
    return {"dismissed": key, "changed": True}


# ---------------------------------------------------------------- 重新整理：使用者改過的東西照著做回去（2026-11-23）
#
# 重新整理會重寫 speakers.json、transcript.json、notes.json。整理開始前先從「現在的樣子」收出使用者改過的東西
# （collect_edits），暫存在 edits.json（整理中途當掉，下一次還拿得到）；整理完照著做回去（replay_edits），
# 做不回去的寫進 process.json 的 edits_lost，edits.json 刪掉。對得上的依據是「同一條聲音、同一組聲音群」與
# 「同一句的開始結束時間」，錄音、分人結果、辨識結果沒變就一定對得上。
# 標題存在 session.json、重新整理不會動；勾掉的待辦與按過「不用」的建議由 meeting.carry_over 帶過去。

EDITS_VERSION = 1
EDIT_OPS = ("name", "merge", "move", "fix", "replace", "edit_line")
PEOPLE_OPS = ("name", "merge", "move", "fix")   # 整理完才做回去的（改字的兩種在重點整理之前做，見 meeting_edits.apply_word_edits）


def _clusters(sp):
    return sorted(str(c) for c in sp.get("clusters") or [])


def _who(sp):
    return meeting_speakers.display_name(sp) if sp else "這位"


def collect_edits(folder):
    """從這一場現在的檔案收出使用者改過的東西（合併、這一句不是他、名字、套用過的寫法）。只讀不寫。"""
    folder = Path(folder)
    info = meeting.read_json(folder / "speakers.json")
    notes = meeting.read_json(folder / "notes.json")
    transcript = meeting.read_json(folder / "transcript.json")
    ops = []
    if isinstance(info, dict) and info.get("status") == "ok":
        speakers = [sp for sp in info.get("speakers") or [] if isinstance(sp, dict) and isinstance(sp.get("id"), str)]
        by_id = {sp["id"]: sp for sp in speakers}
        for sp in speakers:
            if sp.get("merged_from"):
                ops.append({"op": "merge", "into": sp["id"], "track": sp.get("track"), "clusters": _clusters(sp),
                            "from": [x for x in sp["merged_from"] if isinstance(x, str)], "label": _who(sp)})
        for row in info.get("sentences") or []:
            if isinstance(row, dict) and row.get("moved_by") == "user" and row.get("speaker") in by_id:
                to = by_id[row["speaker"]]
                ops.append({"op": "move", "start": row.get("start"), "end": row.get("end"), "source": row.get("track"),
                            "to": to["id"], "to_clusters": _clusters(to), "label": _who(to)})
        for sp in speakers:
            if sp.get("name_source") == "user" and isinstance(sp.get("name"), str) and sp["name"].strip():
                ops.append({"op": "name", "speaker": sp["id"], "clusters": _clusters(sp), "name": sp["name"].strip(),
                            "is_me": bool(sp.get("is_me"))})
    if isinstance(notes, dict):
        segs = (transcript or {}).get("segments") if isinstance(transcript, dict) else None
        for f in meeting.suggestions_of(dict(notes)).get("fixes") or []:
            if not f.get("applied") or f.get("superseded"):
                continue
            seg = segs[f["segment"]] if isinstance(segs, list) and f["segment"] < len(segs) and isinstance(segs[f["segment"]], dict) else {}
            ops.append({"op": "fix", "start": f["start"], "end": f["end"], "source": seg.get("source"), "offset": f["offset"],
                        "heard": f["heard"], "name": f["name"], "speaker": f.get("speaker")})
        import meeting_edits   # 改一句、整場取代（照順序；重新整理時在重點整理之前做回去）
        ops += [dict(op) for op in meeting_edits.word_edits(notes)]
    return ops


def _edit_text(op):
    """給人看的一句：這個修改是什麼。"""
    if op["op"] == "name":
        return f"把說話者改名為「{op['name']}」"
    if op["op"] == "merge":
        return f"把 {len(op.get('from') or [])} 位說話者併進「{op.get('label') or op['into']}」"
    if op["op"] == "move":
        return f"{meeting.clock(float(op.get('start') or 0))} 那一句改給「{op.get('label') or op['to']}」"
    if op["op"] == "edit_line":
        return f"{meeting.clock(float(op.get('start') or 0))} 那一句改過的字"
    if op["op"] == "replace":
        return f"「{op.get('from')}」全部改成「{op.get('to')}」"
    return f"「{op['heard']}」改寫成「{op['name']}」"


def stash_edits(folder):
    """重新整理開始前：收出使用者改過的東西，存進 edits.json（上一次整理中途停掉留下的也一起帶著）。回傳收到的修改。"""
    folder = Path(folder)
    pending = meeting.read_json(folder / EDITS)
    old = pending.get("ops") if isinstance(pending, dict) and isinstance(pending.get("ops"), list) else []
    ops = [op for op in old if isinstance(op, dict) and op.get("op") in EDIT_OPS]
    for op in collect_edits(folder):
        if op not in ops:
            ops.append(op)
    if ops:
        meeting.write_json(folder / EDITS, {"version": EDITS_VERSION, "ops": ops})
    return ops


def _find_by_clusters(info, clusters, track=None, sid=None):
    rows = [sp for sp in info.get("speakers") or [] if _clusters(sp) == clusters and (track is None or sp.get("track") == track)]
    if sid is not None:
        exact = [sp for sp in rows if sp["id"] == sid]
        if exact:
            return exact[0]
        if not clusters:   # 沒有聲音群可以對（例如只有一位的「我」）：只認同一個編號
            return None
    return rows[0] if len(rows) == 1 else None


def _replay_one(folder, op, my_name):
    """照做一個修改；做不回去回一句原因（給人看），做回去了回 None。"""
    info, transcript, notes = _load(folder) if op["op"] != "fix" else (None, None, None)
    if op["op"] == "merge":
        want = set(op["clusters"])
        parts = [sp for sp in info["speakers"] if sp.get("track") == op.get("track") and sp.get("clusters")
                 and set(_clusters(sp)) <= want]
        if not want or {c for sp in parts for c in _clusters(sp)} != want:
            return "重新分人之後，這幾段聲音分得不一樣，對不回去"
        if len(parts) < 2:
            return None   # 重新分人已經把他們分成同一位
        into = next((sp for sp in parts if sp["id"] == op["into"]), max(parts, key=lambda sp: sp.get("seconds") or 0))
        for sp in parts:
            if sp["id"] != into["id"]:
                merge(folder, sp["id"], into["id"])
        return None
    if op["op"] == "move":
        target = _find_by_clusters(info, op["to_clusters"], op.get("source"), op.get("to"))
        if not target:
            return "重新分人之後找不到同一位說話者"
        segs = [s for s in transcript.get("segments") or [] if not s.get("failed") and s.get("source") == op.get("source")
                and abs(s["start"] - float(op["start"])) < 0.01 and abs(s["end"] - float(op["end"])) < 0.01]
        if not segs:
            return "重新辨識之後那一句切得不一樣，對不回去"
        if segs[0].get("speaker") == target["id"]:
            return None
        move_sentence(folder, (segs[0]["start"] + segs[0]["end"]) / 2, target["id"], source=op.get("source"))
        return None
    if op["op"] == "name":
        sp = _find_by_clusters(info, op["clusters"], sid=op["speaker"])
        if not sp:
            return "重新分人之後找不到同一位說話者"
        if (sp.get("name") or "").strip() == op["name"]:
            if sp.get("name_source") != "user":
                rename(folder, sp["id"], op["name"], my_name=my_name)
            return None
        rename(folder, sp["id"], op["name"], my_name=my_name)
        return None
    # fix：找同一句、同一個位置還是原本聽到的寫法，才換
    transcript = meeting.read_json(Path(folder) / "transcript.json")
    notes = meeting.read_json(Path(folder) / "notes.json")
    segs = transcript.get("segments") or []
    hit = None
    for i, s in enumerate(segs):
        if s.get("failed") or abs(s["start"] - float(op["start"])) >= 0.01 or abs(s["end"] - float(op["end"])) >= 0.01:
            continue
        if op.get("source") and s.get("source") != op["source"]:
            continue
        if str(s.get("text") or "")[op["offset"]:op["offset"] + len(op["heard"])] == op["heard"]:
            hit = i
            break
    if hit is None:
        return "重新辨識之後那一句的字不一樣，對不回去"
    sug = notes.setdefault("suggestions", {"names": [], "fixes": []})
    fixes = meeting.suggestions_of(notes)["fixes"]
    same = next((f for f in fixes if f["heard"] == op["heard"] and f["name"] == op["name"] and f["segment"] == hit
                 and f["offset"] == op["offset"]), None)
    if same is None:
        same = {"id": f"f{len(fixes) + 1}", "speaker": op.get("speaker"), "heard": op["heard"], "name": op["name"],
                "segment": hit, "offset": op["offset"], "start": segs[hit]["start"], "end": segs[hit]["end"]}
        notes["suggestions"]["fixes"].append(same)
        meeting.write_json(Path(folder) / "notes.json", notes)
    if same.get("applied"):
        return None
    apply_fix(folder, same["id"])
    return None


def replay_edits(folder, ops, my_name=None):
    """重新整理完：照順序把收到的修改做回去（先合併、再改句子、再名字、最後寫法）。回傳做不回去的（給人看的句子）。
    呼叫的人要拿著這場的整理鎖（meeting_process 跑整理時本來就拿著）。"""
    folder = Path(folder)
    order = {"merge": 0, "move": 1, "name": 2, "fix": 3}
    lost = []
    _REPLAYING.append(True)
    try:
        for op in sorted((o for o in ops or [] if o.get("op") in PEOPLE_OPS), key=lambda o: order.get(o.get("op"), 9)):
            try:
                why = _replay_one(folder, op, my_name)
            except (meeting.RenameError, KeyError, TypeError, ValueError, IndexError, AttributeError) as exc:
                why = str(exc) if isinstance(exc, meeting.RenameError) else "這場的整理檔對不上"
            if why:
                lost.append(f"{_edit_text(op)}：{why}")
    finally:
        _REPLAYING.pop()
    with contextlib.suppress(OSError):
        (folder / EDITS).unlink()
    return lost


# ---------------------------------------------------------------- 重新整理前先問：會丟掉什麼（唯讀）

def _audio_removed(folder, track_name):
    """這條的錄音已經清掉（0.9.17）：重新整理沿用上次的辨識暫存與分人結果，不會重聽、不會重分。"""
    return any(g["name"] == track_name for g in meeting.removed_tracks(folder))


def _diarization_same(folder, track_name):
    if _audio_removed(folder, track_name):
        return (Path(folder) / "diarization" / f"{track_name}.json").is_file()
    wav = Path(folder) / "joined" / f"{track_name}.wav"
    if not wav.is_file():
        wav = Path(folder) / f"{track_name}.wav"
    cache = meeting.read_json(Path(folder) / "diarization" / f"{track_name}.json")
    try:
        return isinstance(cache, dict) and meeting_speakers.same_audio_key(cache.get("key"), wav) and _mask_same(folder, track_name, meeting_speakers.MASK_KEY in cache["key"])
    except OSError:
        return False


def _mask_same(folder, track_name, had_mask):
    """0.9.18：重新整理時辨識／分人聽的提示音遮罩會不會跟上次不一樣（呼叫的人已經確認錄音檔沒變）。
    had_mask：上次的暫存（分人的鑰匙、辨識暫存）有遮罩那一項。有：錄音沒變，遮罩照同一套算法就不會變。
    沒有：這一場在 0.9.18 之後整理過（process.json 有 system_sounds）就照它講的有沒有遮；更早整理的電腦聲音那條拿不準，
    現算一次（只讀錄音、算雜湊）。拿不準就當成會變：預告寧可多列。"""
    if had_mask or track_name != "system":
        return True
    import meeting_system_audio
    sounds = meeting_system_audio.sounds_view(folder)
    if sounds is not None:
        return not sounds["skipped"]
    try:
        return not meeting_system_audio.repeated_sounds(meeting.WavSource(_track_wav(folder, track_name)))
    except Exception:
        return False


def _track_wav(folder, track_name):
    wav = Path(folder) / "joined" / f"{track_name}.wav"
    return wav if wav.is_file() else Path(folder) / f"{track_name}.wav"


def _wav_changed(folder, track_name):
    """這條聲音的錄音檔跟上次整理時不一樣（大小、修改時間、長度任何一樣變了）。拿不準就當成變了：預告寧可多列。"""
    if _audio_removed(folder, track_name):
        return False   # 錄音清掉了：不會重聽，句子照辨識暫存
    wav = _track_wav(folder, track_name)
    try:
        key = meeting_speakers._wav_key(wav)
    except OSError:
        return True
    cache = meeting.read_json(Path(folder) / "diarization" / f"{track_name}.json")
    if isinstance(cache, dict) and isinstance(cache.get("key"), dict):
        return {k: v for k, v in cache["key"].items() if k != meeting_speakers.MASK_KEY} != key
    process = meeting.read_json(Path(folder) / "process.json") or {}
    old = ((process.get("tracks") or {}).get(track_name) or {}).get("seconds") if isinstance(process, dict) else None
    now = meeting_voices.wav_seconds(wav)
    return not (meeting._num(old) and abs(float(old) - now) < 0.05)


def _asr_same(folder, track_name):
    """這條聲音的辨識結果都還在（chunks/ 有涵蓋到錄音結尾）：重新整理會用同一份辨識，句子切法不會變。"""
    chunks = sorted((Path(folder) / "chunks").glob(f"{track_name}-*.json"))
    rows = [meeting.read_json(p) for p in chunks]
    if not rows or any(not isinstance(r, dict) or r.get("version") != 1 for r in rows):
        return False
    if _audio_removed(folder, track_name):
        return True
    wav = Path(folder) / "joined" / f"{track_name}.wav"
    if not wav.is_file():
        wav = Path(folder) / f"{track_name}.wav"
    seconds = meeting_voices.wav_seconds(wav) if wav.is_file() else None
    return bool(seconds) and max(float(r.get("end") or 0) for r in rows) >= seconds - 0.5 \
        and _mask_same(folder, track_name, any("masked" in r for r in rows))


def reprocess_preview(folder):
    """現在重新整理這一場，會丟掉使用者哪些修改（給人看的清單；沒有就空）。只讀不寫、不拿鎖。"""
    folder = check_files(folder)
    ops = collect_edits(folder)
    pending = meeting.read_json(folder / EDITS)
    for op in (pending.get("ops") or []) if isinstance(pending, dict) and isinstance(pending.get("ops"), list) else []:
        if isinstance(op, dict) and op.get("op") in EDIT_OPS and op not in ops:
            ops.append(op)
    info = meeting.read_json(folder / "speakers.json") or {}
    track_of = {sp["id"]: sp.get("track") for sp in info.get("speakers") or [] if isinstance(sp, dict) and "id" in sp}
    will_lose = []
    for op in ops:
        track = op.get("track") or op.get("source") or track_of.get(op.get("speaker") or op.get("into") or op.get("to"))
        why = None
        if op["op"] in ("name", "merge", "move") and track and not _diarization_same(folder, track):
            why = "這條聲音要重新分人，分出來的說話者可能不一樣"
        if not why and op["op"] in ("move", "fix", "edit_line") and (not track or _wav_changed(folder, track) or not _asr_same(folder, track)):
            why = "這條聲音要重新辨識，句子可能切得不一樣"
        if op["op"] == "replace":
            # 取代會整場重做一次；只有「跳過的那幾處」要靠句子對得上，重新辨識過的聲音就可能又被改到
            tracks_skipped = {row.get("source") for row in op.get("skip") or [] if isinstance(row, dict)}
            if any(not t or _wav_changed(folder, t) or not _asr_same(folder, t) for t in tracks_skipped):
                why = f"這條聲音要重新辨識，當初跳過沒改的 {len(op.get('skip') or [])} 處可能會被改到"
        if why:
            will_lose.append({"edit": op["op"], "text": _edit_text(op), "why": why})
    notes = meeting.read_json(folder / "notes.json") or {}
    process = meeting.read_json(folder / "process.json") or {}
    done = [a for a in notes.get("actions") or [] if isinstance(a, dict) and a.get("done") is True]
    removed = [t for t in notes.get("removed_actions") or [] if isinstance(t, str)] if isinstance(notes.get("removed_actions"), list) else []
    summary = process.get("summary") or {}
    tracks = [t["name"] for t in meeting.find_tracks(folder)]
    cached = (summary.get("prompt_version") == meeting.PROMPT_VERSION and summary.get("blocks")
              and len(list((folder / "summary").glob("block-*.json"))) >= summary.get("blocks")
              and not any(_wav_changed(folder, t) for t in tracks))
    if done and not cached:
        for a in done:
            will_lose.append({"edit": "action", "text": f"勾掉的待辦「{str(a.get('text'))[:30]}」",
                              "why": "重點要重新整理，這一條可能寫法不一樣，就不會再是勾掉的"})
    if removed and not cached:
        for t in removed:
            will_lose.append({"edit": "remove_action", "text": f"拿掉的待辦「{t[:30]}」",
                              "why": "重點要重新整理，同一件事可能換個寫法又列出來"})
    return {"edits": len(ops), "will_lose": will_lose}
