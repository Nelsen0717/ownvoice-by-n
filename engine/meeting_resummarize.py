"""只重整重點（2026-11-28）：改過字之後，只把重點、待辦、概述與三份 md 照現在的逐字稿重寫一次。

  meeting_names.py resummarize <場次> [--kind meeting|talk]   → 立刻回 {"started": true}，在背景行程跑

- 不辨識、不分人、不重建句子：讀現在的 transcript.json（含改過的字）與 speakers.json，段落照會後整理同一種做法從句子重組。
- 重點快取照原本的鑰匙（提示版本＋種類＋這一塊的文字或每行文字加說話人），沒改到的塊直接沿用，只有改到的塊叫模型。
- 跟會後整理共用同一把鎖：指令這一頭先拿鎖、再把鎖交給背景行程（同一個開啟的檔），中間不會有空檔讓別的行程插進來。
  背景行程結束鎖就自動放開；它在跑的時候 sessions 看到的是「整理中」，進度照會後整理的方式寫（process.json 的 steps、
  process.log 的「這一輪整理開始」與「[整理] 第 x/y 塊」）。
- 可以退回：整個重整是一個 _held_action（notes.json、三份 md、session.json 改之前的位元組都存進退回快照）。
  做不成就什麼都不改，process.json 放回原本那份、多記一筆 resummarize.failed（白話一句）。
- 保留不重做的：標題、名字與寫法建議、「你記的」、使用者勾掉或刪掉的待辦（carry_over）。
- 種類：--kind 有給就改這一場的種類（寫進 session.json，退回時一起退），沒給照 session.json，再沒有就是會議；一個人講不列待辦。
"""
import os
import subprocess
import sys
import time
from datetime import datetime
from pathlib import Path

import meeting
import meeting_edits
import meeting_outline
import meeting_review
import meeting_speakers

ENGINE = Path(__file__).resolve().parent
LOG = "process.log"


class ResummarizeError(meeting_review.ReviewError):
    pass


def _check(folder, data_dir):
    folder = meeting_review.require_session(folder)
    if meeting_review._recording_folder(data_dir) == folder.name:
        raise ResummarizeError("這場還在錄音，錄完整理好之後才能重整重點", code="recording")
    if meeting.session_kind(folder) != "processed":
        raise ResummarizeError("這場還沒整理好，請先「重新整理」這一場")
    meeting_review.check_files(folder, need=("transcript.json", "notes.json"))
    return folder


def start(folder, data_dir, kind=None, python=None):
    """拿鎖 → 開背景行程（鎖交給它）→ 立刻回。拿不到鎖（正在整理或有修改正在存）就回錯、什麼都不做。"""
    from meeting_process import acquire_folder_lock
    folder = _check(folder, data_dir)
    try:
        handle = acquire_folder_lock(folder)
    except OSError as exc:
        raise ResummarizeError(meeting_review.write_error(exc)) from exc
    if handle is None:
        if meeting_review._lock_role(folder) == "edit":
            raise ResummarizeError("這場有另一個修改正在存，請再試一次", code="busy")
        raise ResummarizeError("這場正在整理，等整理完再重整重點", code="busy")
    try:
        _check(folder, data_dir)   # 拿到鎖之後再看一次（剛好有人在中間改壞了檔）
        fd = handle.fileno()
        cmd = [python or sys.executable, str(ENGINE / "meeting_process.py"), str(folder), "--resummarize",
               "--data-dir", str(Path(data_dir).expanduser()), "--lock-fd", str(fd)]
        if kind:
            cmd += ["--kind", kind]
        with open(folder / LOG, "ab") as log:
            subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=log, stderr=log, pass_fds=(fd,),
                             start_new_session=True, close_fds=True, cwd=str(ENGINE),
                             env={**os.environ, "PYTHONDONTWRITEBYTECODE": "1"})
    finally:
        handle.close()   # 背景行程手上有同一個開啟的檔，鎖跟著它；這一頭關掉不會放開
    return {"started": True}


def adopt_lock(fd):
    """背景行程：接手指令那一頭交過來的鎖，鎖檔改寫成自己的行程編號。"""
    handle = os.fdopen(int(fd), "a+")
    handle.seek(0)
    handle.truncate()
    handle.write(f"{os.getpid()}\n")
    handle.flush()
    return handle


BEFORE = ".resummarize-before.json"
INTERRUPTED = "上次整理到一半被中斷了，可以再按一次"


def settle_interrupted(folder):
    """讀這一場的指令（sessions、speakers）先呼叫：只重整重點的行程不在了（被砍、當掉），process.json 卻還掛著
    resummarize.running → 放回上一輪的 process.json、記 resummarize.failed，畫面馬上回到可以按的狀態。
    行程還活著（還拿著整理鎖）或別人正拿著鎖就不動。回傳有沒有處理。"""
    folder = Path(folder)
    before = folder / BEFORE
    process = meeting.read_json(folder / "process.json", {}) or {}
    running = isinstance(process, dict) and isinstance(process.get("resummarize"), dict) and process["resummarize"].get("running")
    if not running and not before.exists():
        return False
    if meeting_review._processing_now(folder) or meeting_review._editing_now(folder):
        return False   # 還在跑（不等鎖，畫面每幾秒就問一次）
    from meeting_process import acquire_folder_lock
    try:
        handle = acquire_folder_lock(folder, role="edit")
    except OSError:
        return False
    if handle is None:   # 還在跑，或有別的指令正拿著鎖
        return False
    try:
        process = meeting.read_json(folder / "process.json", {}) or {}
        running = isinstance(process, dict) and isinstance(process.get("resummarize"), dict) and process["resummarize"].get("running")
        if running:
            old = meeting.read_json(before, None)
            back = dict(old) if isinstance(old, dict) else {k: v for k, v in process.items() if k not in ("pid",)}
            if not isinstance(old, dict):
                back.update(state="done", done=True)
            back["resummarize"] = {"at": datetime.now().isoformat(timespec="seconds"), "failed": INTERRUPTED}
            meeting.write_json(folder / "process.json", back)
        before.unlink(missing_ok=True)
        return bool(running)
    finally:
        handle.close()


def _begin(folder, log_offset):
    """process.json 換成「這一輪在跑」：沿用上一輪的辨識與分人紀錄，拿掉 summary 與 names 兩步（畫面就顯示正在整理重點）。
    上一輪的 process.json 先存一份在 .resummarize-before.json：行程中途被砍，settle_interrupted 拿它放回去。"""
    old = meeting.read_json(folder / "process.json", {}) or {}
    old = old if isinstance(old, dict) else {}
    meeting.write_json(folder / BEFORE, old)
    run = dict(old)
    run.pop("failure", None)
    steps = dict(old.get("steps") or {}) if isinstance(old.get("steps"), dict) else {}
    names_step = steps.pop("names", None)
    steps.pop("summary", None)
    steps.pop("outline", None)
    run.update(started=datetime.now().isoformat(timespec="seconds"), state="running", pid=os.getpid(), done=False,
               steps=steps, log_offset=log_offset, resummarize={"running": True, "pid": os.getpid()},
               summary={"blocks": 0, "cached": 0, "failed": [], "dropped_points": [], "notes": []})
    run.pop("outline", None)
    meeting.write_json(folder / "process.json", run)
    return old, run, names_step


def run(folder, data_dir, generate=None, models=None, progress=print, convert=None, kind=None, log_offset=None, embed=None):
    """背景行程的本體（呼叫的人已經拿著鎖）。回傳寫進 process.json 的 resummarize 那一筆。"""
    folder = Path(folder)
    t0 = time.monotonic()
    try:   # 按下去之前的 process.json 原樣：復原時種類與 resummarize 那一筆跟著退（2026-11-28）
        process_before = (folder / "process.json").read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        process_before = None
    old_process, process, names_step = _begin(folder, log_offset)
    progress(f"== 這一輪整理開始 {process['started']}（只重整重點，行程 {os.getpid()}）==")
    record = None
    try:
        with meeting_review._held_action(folder, "resummarize", data_dir, process_before=process_before):
            record = _resummarize(folder, process, generate, models, progress, convert, kind, old_process, embed)
    except BaseException as exc:
        # 檔案已經全部放回原樣；process.json 也放回原本那份，多記這次沒做成
        if isinstance(exc, ResummarizeError):
            failure = {"reason": "resummarize", "text": str(exc)}
        else:
            failure = meeting.classify_failure(exc) if isinstance(exc, Exception) else {"reason": "unknown", "text": "被中斷了"}
        back = dict(old_process)
        back["resummarize"] = {"at": datetime.now().isoformat(timespec="seconds"), "failed": failure["text"],
                               "seconds": round(time.monotonic() - t0, 1)}
        meeting.write_json(folder / "process.json", back)
        (folder / BEFORE).unlink(missing_ok=True)
        progress(f"[失敗] 重整重點沒有做成：{failure['text']}（{type(exc).__name__}: {exc}）；記錄維持原本的樣子")
        if models is not None:
            models.release()
        raise
    record["seconds"] = round(time.monotonic() - t0, 1)
    if names_step is not None:
        process["steps"]["names"] = names_step
    process.update(state="done", done=True, finished=datetime.now().isoformat(timespec="seconds"),
                   resummarize=record, peak_rss_mb=meeting.peak_rss_mb())
    process["total_seconds"] = round(sum(v for v in process["steps"].values() if isinstance(v, (int, float))), 2)
    meeting.write_json(folder / "process.json", process)
    (folder / BEFORE).unlink(missing_ok=True)
    if models is not None:
        models.release()
    progress(f"[整理] 重整重點完成：{record['blocks_total']} 塊裡重寫 {record['blocks_redone']} 塊，花 {record['seconds']} 秒")
    return record


def _resummarize(folder, process, generate, models, progress, convert, kind, old_process=None, embed=None):
    transcript = meeting.read_json(folder / "transcript.json")
    notes = meeting.read_json(folder / "notes.json")
    if not isinstance(transcript, dict) or not isinstance(notes, dict):
        raise ResummarizeError("這場的逐字稿或記錄讀不懂")
    speakers = meeting.read_json(folder / "speakers.json") if (folder / "speakers.json").is_file() else None
    speakers = speakers if isinstance(speakers, dict) else None
    info = meeting.read_json(folder / "session.json", {}) or {}
    info = info if isinstance(info, dict) else {}
    new_info = None
    if kind in ("meeting", "talk") and info.get("kind") != kind:
        new_info = {**info, "kind": kind}   # 跟新的記錄一起在最後才寫：中途死掉就什麼都沒變
    kind = kind or (info.get("kind") if info.get("kind") in ("meeting", "talk") else None) or "meeting"
    process["kind"] = kind

    segs = transcript.get("segments") or []
    paragraphs = meeting.build_paragraphs(segs)
    for para in paragraphs:
        if not para.get("failed"):
            para["text"], _ = meeting.collapse_repeats(para["text"])
    if not paragraphs:
        raise ResummarizeError("這場沒有逐字稿內容，沒有東西可以整理")
    has_speakers = bool(speakers and speakers.get("status") == "ok")

    def speaker_label(p):
        return meeting_speakers.label_of(speakers, p.get("speaker"))

    gen = generate
    if gen is None and models is not None:
        gen = models.generate
        process["models"] = {**(process.get("models") or {}), "summary": models.summary_name()}
    if gen is None:
        raise ResummarizeError("沒有整理用的模型")
    t = meeting.now()
    keep = {}
    ok, overview, sections, failed_blocks, action_rows = meeting.summarize_paragraphs(
        folder, paragraphs, segs, speakers, has_speakers, speaker_label, kind, gen, convert, process, lambda m: progress(m), keep=keep)
    process["steps"]["summary"] = round(meeting.now() - t, 2)
    process["summary"]["ok"] = ok
    meeting.write_json(folder / "process.json", process)
    if not ok:
        raise ResummarizeError("這次重點沒有整理出來；記錄維持原本的樣子")
    if len(failed_blocks) > len(notes.get("failed_blocks") or []):
        # 有塊這次沒整理成（原本是好的）：不拿缺一塊的重點換掉完整的那份
        raise ResummarizeError(f"有 {len(failed_blocks)} 塊這次沒整理成；記錄維持原本的樣子，可以再按一次")
    # 分組、概述、待辦、標人任何一步出錯改用保底做法（上一輪沒有這樣）：不拿降級的結果換掉原本那份
    worse = meeting.summary_degraded(process["summary"]) - meeting.summary_degraded((old_process or {}).get("summary"))
    if worse:
        steps = "、".join(meeting.DEGRADED_STEPS[k] for k in sorted(worse))
        raise ResummarizeError(f"整理重點時「{steps}」這一步沒做成；記錄維持原本的樣子，可以再按一次")

    outline = None
    if kind != "talk":
        # 說定的事、誰說要做什麼、照議題（0.9.19）
        t = meeting.now()
        if embed is None and models is not None:
            embed = getattr(models, "embed", None)
        outline = meeting_outline.run_step(folder, paragraphs, segs, keep, meeting_speakers.display_labels(speakers), gen, embed,
                                           convert, lambda m: progress(m), process)
        process["steps"]["outline"] = round(meeting.now() - t, 2)
        meeting.write_json(folder / "process.json", process)
        if outline.get("ok") is not True and meeting_outline.get(notes) is not None:
            # 原本有做成的那一份：不拿做不成的換掉
            raise ResummarizeError("整理說定的事與議題時沒有做完；記錄維持原本的樣子，可以再按一次")
    yours = [s for s in notes.get("sections") or [] if isinstance(s, dict) and s.get("title") == meeting_edits.YOURS]
    new = dict(notes)
    new.update(ok=True, overview=overview,
               sections=[{"title": s["title"], "points": [{"text": p["text"], "speaker": p.get("speaker"), **({"src": p["src"]} if p.get("src") else {})}
                                                  for p in s["points"]]} for s in sections] + yours,
               actions=action_rows if kind != "talk" else [],
               failed_blocks=[{"start": b["start"], "end": b["end"]} for b in failed_blocks])
    new.pop("removed_actions", None)
    if outline is not None:
        new["outline"] = outline   # 原本就有這一格的話留在原位，什麼都沒變時 notes.json 一個位元組都不差
    else:
        new.pop("outline", None)
    meeting.carry_over(notes, new)
    edits = meeting_edits.word_edits(notes)
    if edits:
        new["summarized_edits"] = len(edits)
    if new_info is not None:
        meeting.write_json(folder / "session.json", new_info)
        progress(f"[整理] 這一場改成{'一個人講' if kind == 'talk' else '會議'}")
    meeting.write_json(folder / "notes.json", new)
    length = notes.get("length") or meeting.human_length(float(transcript.get("duration_seconds") or 0))
    meeting.render_documents(folder, new.get("title") or transcript.get("title") or "", notes.get("when") or "", length,
                             paragraphs, new, speakers)
    blocks = process["summary"]["blocks"]
    return {"at": datetime.now().isoformat(timespec="seconds"), "blocks_total": blocks,
            "blocks_redone": blocks - process["summary"]["cached"], "kind": kind}
