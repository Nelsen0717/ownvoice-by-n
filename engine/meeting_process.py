"""會議錄音會後處理的命令列。

  python engine/meeting_process.py <這場的資料夾>

在同一個資料夾留下 transcript.json、speakers.json、逐字稿.md、重點.md、會議記錄.md、process.json。
分人（誰在說話）用本機的 FluidAudio 命令列；工具或模型不在、失敗或逾時，照樣產出沒有說話者的記錄。
中途被中斷（關機、睡著、當掉）後重跑同一個指令，會接著做完。全程不連網。
同一場同時只會有一個整理行程：資料夾裡的 .processing.lock 由作業系統的檔案鎖保護，
另一個行程正拿著時直接結束、結束碼 75（EX_TEMPFAIL），行程不在了鎖就自動放開。

工作用的資料夾（--data-dir）預設在 .build/meeting-process/data。原聲 App 呼叫時會傳 App 自己的資料夾，
這時只讀字庫提示與模型：learning.sqlite3 以唯讀開啟，不改歷史、錄音或素材庫；
資料夾裡少了 automatic-edits.json 以外的必要子資料夾時，載入程式仍可能建立空資料夾。
"""
import fcntl
import json
import time
import argparse
import os
import shutil
import signal
import subprocess
import sys
from pathlib import Path

ENGINE = Path(__file__).resolve().parent
sys.path.insert(0, str(ENGINE))
REAL = Path.home() / "Library/Application Support/OwnVoice"
LOCK_NAME = ".processing.lock"
BUSY_EXIT = 75


LOCK_RETRY_S = 0.3


def acquire_folder_lock(folder, role=None):
    """拿到這一場的整理鎖就回傳檔案（行程結束前不要關）；別的行程拿著就回傳 None。
    鎖檔內容是拿著它的行程編號；畫面上的改檔指令另外寫上 role="edit"，sessions 才分得出是會後整理在跑、還是只是有指令在改檔。"""
    handle = open(Path(folder) / LOCK_NAME, "a+")
    # 畫面查狀態（sessions）會用共享鎖探一下、馬上放掉；剛好撞上那一瞬間不算「別人拿著」，短暫重試（最多約 0.3 秒）
    deadline = time.monotonic() + LOCK_RETRY_S
    while True:
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                handle.close()
                return None
            time.sleep(0.01)
    handle.seek(0)
    handle.truncate()
    handle.write(f"{os.getpid()} {role}\n" if role else f"{os.getpid()}\n")
    handle.flush()
    if has_redo_leftover(folder):
        # 上一次 --redo-asr 做到一半被砍留下的備份：拿到鎖的第一個指令當下處理（放回或丟掉），之後再也沒有舊備份可以蓋使用者的修改
        try:
            RedoAsr(folder).settle()
        except Exception as exc:
            handle.close()
            raise OSError(5, f"這場上次重新辨識留下的備份放不回去（{type(exc).__name__}）") from exc
    try:   # 電腦聲音那條記著「已經清掉」、檔卻還在（上次刪到一半被砍）：只補刪那一筆記下的檔名
        import meeting_system_audio
        meeting_system_audio.settle_pending(folder)
    except Exception:
        pass
    try:   # 分人做到一半被砍留下的遮罩暫存檔（整條電腦聲音的複本，0.9.18）：拿到鎖就清，不等下一次真的要分人
        import meeting_speakers
        meeting_speakers.sweep_masked_temps(folder)
    except Exception:
        pass
    return handle


SEED_VOCAB_ENV = "OWNVOICE_MEETING_SEED_VOCAB"


def prepare_environment(data_dir):
    os.environ["HF_HUB_OFFLINE"] = "1"
    data_dir = Path(data_dir).expanduser()
    data_dir.mkdir(parents=True, exist_ok=True)
    os.environ["OWNVOICE_DATA_DIR"] = str(data_dir)
    for role, name in (("OWNVOICE_ASR_PATH", "mlx-community--whisper-large-v3-turbo"), ("OWNVOICE_REWRITE_PATH", "mlx-community--Qwen3-4B-4bit")):
        model = REAL / "models" / name
        if role not in os.environ and model.is_dir():
            os.environ[role] = str(model)
    # 字庫提示：App 正式呼叫時 --data-dir 就是正式資料目錄，本來就讀得到，不用複製。拿拋棄式資料夾跑（測試、驗收）
    # 預設不複製使用者的 automatic-edits.json（學到的用詞是私人資料）；要 OWNVOICE_MEETING_SEED_VOCAB=1 才複製這一個檔。
    source, target = REAL / "automatic-edits.json", data_dir / "automatic-edits.json"
    if os.environ.get(SEED_VOCAB_ENV) == "1" and source.is_file() and not target.exists():
        shutil.copy2(source, target)
    return data_dir


def main(argv=None):
    parser = argparse.ArgumentParser(description="會議錄音會後處理（全本機）")
    parser.add_argument("folder", help="這場錄音的資料夾（裡面有 mic.wav 等）")
    parser.add_argument("--no-summary", action="store_true", help="只做逐字稿，不整理重點")
    parser.add_argument("--no-speakers", action="store_true", help="不分說話者（分人工具：OWNVOICE_DIARIZER 或 .build/diarizer/fluidaudiocli）")
    parser.add_argument("--kind", choices=("meeting", "talk"), default=None,
                        help="meeting＝會議、talk＝一個人講（不產生「要做的事」）。有給就照給的；沒給讀 session.json 的 kind；都沒有就是會議")
    parser.add_argument("--data-dir", default=str(ENGINE.parent / ".build/meeting-process/data"))
    parser.add_argument("--redo-asr", action="store_true",
                        help="丟掉這一場的辨識暫存（chunks/）整場重新辨識：改了會議用詞或個人字庫之後，讓舊場次照新的詞重聽一次")
    parser.add_argument("--keep-system-audio", action="store_true",
                        help="整理完不自動清掉電腦聲音那條錄音（App 設定關掉自動清時帶；環境變數 OWNVOICE_KEEP_SYSTEM_AUDIO=1 也一樣）")
    parser.add_argument("--resummarize", action="store_true", help=argparse.SUPPRESS)   # 只重整重點（meeting_names.py resummarize 開的背景行程）
    parser.add_argument("--lock-fd", type=int, default=None, help=argparse.SUPPRESS)    # 指令那一頭拿好、交過來的整理鎖
    args = parser.parse_args(argv)
    folder = Path(args.folder).expanduser().resolve()
    if not folder.is_dir():
        print(f"找不到資料夾：{folder}", file=sys.stderr)
        return 2
    if args.resummarize:
        return _resummarize(args, folder)
    lock = acquire_folder_lock(folder)
    if lock is None:
        print("另一個整理行程正在處理這一場，這次不重複跑", file=sys.stderr)
        return BUSY_EXIT
    data_dir = prepare_environment(args.data_dir)
    import meeting
    redo = None
    if args.redo_asr:
        redo = RedoAsr(folder)
        try:
            print(f"[辨識] 收起辨識暫存 {redo.begin()} 塊，整場重新辨識（做不成會整場放回去）", flush=True)
        except RedoAsrNotStarted as exc:
            print(f"[失敗] {exc.strerror}", file=sys.stderr, flush=True)
            lock.close()
            return 1
    try:
        # 這一輪開始：先把 process.json 換成這一輪的（畫面不會讀到上一輪的「都完成了」），紀錄裡標出這一輪從哪裡開始
        offset = _log_offset()
        run = meeting.begin_run(folder, log_offset=offset)
        print(f"== 這一輪整理開始 {run['started']}（行程 {os.getpid()}）==", flush=True)
        code = _run(args, folder, data_dir)
        if redo is not None:
            reason = redo.failure(redo.old_notes())
            if reason:
                raise RedoAsrFailed(reason)
            redo.finish(data_dir)
        if code == 0:
            _after_success(folder, args, redo)
        return code
    except BaseException as exc:
        if redo is not None:
            reason = str(exc) if isinstance(exc, RedoAsrFailed) else meeting.classify_failure(exc)["text"] if isinstance(exc, Exception) else "被中斷了"
            redo.restore(reason)
            print(f"[失敗] 重新辨識沒有做成：{reason}；這一場維持按下去之前的樣子", file=sys.stderr, flush=True)
            if isinstance(exc, Exception):
                return 1
            raise
        if isinstance(exc, Exception):
            meeting.record_failure(folder, exc)
        try:   # 這一場有隨手記：失敗頁照樣讀得到「你記的」（不動 process.json、不寫 md）
            import meeting_live_fold
            meeting_live_fold.ensure_user_notes(folder)
        except Exception:
            pass
        if not isinstance(exc, Exception):
            raise
        failure = meeting.classify_failure(exc)
        print(f"[失敗] {failure['text']}（{type(exc).__name__}: {exc}）", file=sys.stderr, flush=True)
        raise


def _after_success(folder, args, redo):
    """這一輪整理成功之後（拿著鎖）：電腦聲音那條幾乎沒聲音就清掉（meeting_system_audio）；--redo-asr 時講一句錄音清掉的那條沒有重聽。
    這一步出任何錯都不讓整理變成失敗（錄音照留）。"""
    import meeting
    if redo is not None and redo.kept_tracks:
        from datetime import datetime
        process = meeting.read_json(folder / "process.json", {}) or {}
        if isinstance(process, dict):
            process["redo_asr"] = {"at": datetime.now().isoformat(timespec="seconds"),
                                   "note": "電腦聲音那條的錄音已經清掉，沒辦法重聽；那一條沿用原本聽出來的句子，只有麥克風重新辨識"}
            meeting.write_json(folder / "process.json", process)
    try:
        import meeting_system_audio
        meeting_system_audio.after_processing(folder, keep=args.keep_system_audio, redo=redo is not None,
                                              progress=lambda m: print(m, flush=True))
    except Exception as exc:
        print(f"[電腦聲音] 沒有自動清（{type(exc).__name__}），錄音照留", flush=True)


class RedoAsrFailed(RuntimeError):
    """--redo-asr 沒做成（已經整場放回按下去之前的樣子）。"""


class RedoAsrNotStarted(OSError):
    """--redo-asr 連備份都做不成（磁碟滿等）：整個不開始，這一場一個位元組都沒動。"""


class RedoAsr:
    """--redo-asr 的保險（2026-11-28 驗收第 1 條；重驗後改）：重新辨識之前把這一場會被改的東西收進 .redo-asr-before/，
    做不成就整場放回去（含辨識暫存與退回快照）。

    備份要嘛完整、要嘛不存在：先寫在 .redo-asr-before.tmp/，最上層的檔全部抄完、記下每個檔的 sha256（manifest.json），
    寫完成記號再改名成 .redo-asr-before/，之後才把 chunks/ 與退回快照搬進去。沒有完成記號的一律丟掉、永遠不放回；
    抄不成（磁碟滿）就整個不開始。

    殘留的備份（行程被砍）活不過「下一個碰這一場的指令」：acquire_folder_lock 每次拿到鎖都先呼叫 settle()，
    畫面的 sessions／speakers 也會順手拿一次鎖（meeting_review._settle）。這時候這一場還沒被任何指令改過（改檔的指令都要先拿鎖），
    放回去是安全的；放回後備份立刻刪掉。

    別的路改過的檔不蓋：這一輪寫最上層的檔之前，meeting.atomic_write_bytes 先把「檔名＋要寫成的 sha256」記進 journal。
    放回時一個檔現在的內容跟備份不同，只有在它等於這一輪自己寫過的某個內容時才放回；
    不是（例如畫面直接寫了 session.json 的種類），代表這一輪之後別人改過，那個檔留著，記在 process.json 的 redo_asr.kept。"""
    DIR = ".redo-asr-before"
    TMP = ".redo-asr-before.tmp"
    DONE = "complete"
    SKIP = {LOCK_NAME, "process.log"}

    def __init__(self, folder):
        self.folder = Path(folder)
        self.backup = self.folder / self.DIR
        self.tmp = self.folder / self.TMP
        self.kept_tracks = []   # 錄音已經清掉、沒辦法重聽的聲音（那幾條的辨識暫存留在原位）

    def _top_files(self):
        return [p for p in sorted(self.folder.iterdir())
                if p.is_file() and not p.is_symlink() and p.suffix != ".wav" and p.name not in self.SKIP and not p.name.startswith(".")]

    @staticmethod
    def _sha(path):
        import hashlib
        return hashlib.sha256(Path(path).read_bytes()).hexdigest()

    @classmethod
    def stop_journal(cls):
        import meeting
        meeting.WRITE_JOURNAL = None

    def begin(self):
        """收起來；回傳丟掉的辨識暫存塊數。備份做不成丟 RedoAsrNotStarted（這一場沒動）。"""
        import meeting
        self.settle()   # 呼叫的人拿著鎖：上一次留下的先處理掉
        try:
            files = self.tmp / "files"
            files.mkdir(parents=True)
            os.chmod(self.tmp, 0o700)
            manifest = {}
            for p in self._top_files():
                shutil.copy2(p, files / p.name)
                manifest[p.name] = self._sha(files / p.name)
                if manifest[p.name] != self._sha(p):
                    raise OSError(5, "備份的檔跟原本的不一樣")
            summary = self.folder / "summary"
            if summary.is_dir() and not summary.is_symlink():
                # 重點的快取也抄一份：只有一部分辨識失敗時這一輪會照剩下的字重寫快取，放回時要一起放回（0.9.17 發現）
                shutil.copytree(summary, self.tmp / "summary", symlinks=True)
            meeting.atomic_write(self.tmp / "manifest.json", json.dumps(manifest, ensure_ascii=False))
            meeting.atomic_write(self.tmp / self.DONE, "ok\n")
            os.rename(self.tmp, self.backup)
        except OSError as exc:
            shutil.rmtree(self.tmp, ignore_errors=True)
            raise RedoAsrNotStarted(exc.errno or 5, "重新辨識沒有開始：先備份這一場的檔案時寫不進去（磁碟可能滿了），"
                                                   "這一場什麼都沒動") from exc
        meeting.WRITE_JOURNAL = (self.folder, self.backup / "journal")
        n = 0
        chunks = self.folder / "chunks"
        if chunks.is_dir() and not chunks.is_symlink():
            n = sum(1 for p in chunks.glob("*.json") if p.is_file())
            removed = [g["name"] for g in meeting.removed_tracks(self.folder)]
            os.rename(chunks, self.backup / "chunks")
            # 錄音已經清掉的那條（0.9.17）沒有錄音可以重聽：它的辨識暫存抄一份放回原位，這一輪照舊沿用那一條聽出來的句子
            for name in removed:
                rows = [p for p in sorted((self.backup / "chunks").glob(f"{name}-*.json"))
                        if p.is_file() and meeting.CHUNK_NAME.match(p.name) and meeting.CHUNK_NAME.match(p.name).group("name") == name]
                if not rows:
                    continue
                self.kept_tracks.append(name)
                try:
                    chunks.mkdir(exist_ok=True)
                    for p in rows:
                        shutil.copy2(p, chunks / p.name)
                        n -= 1
                except OSError as exc:   # 抄不回來（磁碟滿）：整場放回、不開始
                    self.restore(None)
                    raise RedoAsrNotStarted(exc.errno or 5, "重新辨識沒有開始：錄音清掉的那條的辨識暫存抄不回去（磁碟可能滿了），"
                                                           "這一場什麼都沒動") from exc
        undo = self.folder / "diarization" / "undo"
        if undo.is_dir() and not undo.is_symlink():
            os.rename(undo, self.backup / "undo")   # 整理會把退回快照清掉；先收起來，做成了才清
        return n

    def failure(self, old):
        """這一輪做完之後看結果（old：收起來的那份 notes.json）：沒問題回 None，有問題回白話一句。"""
        import meeting
        process = meeting.read_json(self.folder / "process.json", {}) or {}
        notes = meeting.read_json(self.folder / "notes.json", {}) or {}
        notes = notes if isinstance(notes, dict) else {}
        bad = process.get("failed_chunks") or []
        if bad:
            return f"有 {len(bad)} 小段這次辨識失敗"
        if old.get("ok") and not notes.get("ok"):
            return "這次重點沒有整理出來"
        if len(notes.get("failed_blocks") or []) > len(old.get("failed_blocks") or []):
            return f"有 {len(notes['failed_blocks'])} 塊重點這次沒整理成"
        old_process = meeting.read_json(self.backup / "files" / "process.json", {}) or {}
        worse = meeting.summary_degraded(process.get("summary")) - meeting.summary_degraded(
            old_process.get("summary") if isinstance(old_process, dict) else None)
        if worse:
            return "整理重點時「" + "、".join(meeting.DEGRADED_STEPS[k] for k in sorted(worse)) + "」這一步沒做成"
        return None

    def old_notes(self):
        import meeting
        notes = meeting.read_json(self.backup / "files" / "notes.json", {}) or {}
        return notes if isinstance(notes, dict) else {}

    def _written(self):
        """這一輪自己寫過的：{檔名: {sha256…}}。"""
        out = {}
        try:
            text = (self.backup / "journal").read_text(encoding="utf-8")
        except OSError:
            return out
        for line in text.splitlines():
            name, _, sha = line.partition("\t")
            if name and sha:
                out.setdefault(name, set()).add(sha)
        return out

    def restore(self, reason):
        """整場放回收起來的樣子（呼叫的人拿著鎖、備份是完整的）；reason 有給就在 process.json 多記一筆 redo_asr.failed。
        回傳沒蓋掉的檔名（別的路改過的）。"""
        import meeting
        self.stop_journal()
        files = self.backup / "files"
        manifest = meeting.read_json(self.backup / "manifest.json", {}) or {}
        written = self._written()
        kept = []
        for p in self._top_files():   # 這一輪新多出來的檔：是這一輪自己寫的才刪
            if p.name not in manifest:
                if self._sha(p) in written.get(p.name, ()):
                    p.unlink()
                else:
                    kept.append(p.name)
        for name, sha in sorted(manifest.items()):
            src, dst = files / name, self.folder / name
            if not src.is_file():
                continue
            if dst.is_file():
                now = self._sha(dst)
                if now == sha:
                    continue
                if now not in written.get(name, ()):
                    kept.append(name)   # 這一輪之後別的路改過：不蓋
                    continue
            os.replace(src, dst)
        for name, target in (("chunks", self.folder / "chunks"), ("undo", self.folder / "diarization" / "undo"),
                             ("summary", self.folder / "summary")):
            if (self.backup / name).is_dir():
                if target.is_dir():
                    shutil.rmtree(target)
                target.parent.mkdir(parents=True, exist_ok=True)
                os.rename(self.backup / name, target)
        shutil.rmtree(self.backup, ignore_errors=True)
        if reason:
            from datetime import datetime
            process = meeting.read_json(self.folder / "process.json", {}) or {}
            process = process if isinstance(process, dict) else {}
            process["redo_asr"] = {"at": datetime.now().isoformat(timespec="seconds"),
                                   "failed": f"重新辨識沒有做成：{reason}；這一場維持按下去之前的樣子",
                                   **({"kept": sorted(kept)} if kept else {})}
            meeting.write_json(self.folder / "process.json", process)
        return kept

    def settle(self):
        """拿著鎖時呼叫：寫到一半的備份丟掉；完整的（上一次做到一半被砍）放回去再刪掉。回傳有沒有處理。"""
        did = False
        if self.tmp.exists():
            shutil.rmtree(self.tmp, ignore_errors=True)   # 沒寫完的備份永遠不放回
            did = True
        if self.backup.exists():
            if (self.backup / self.DONE).is_file():
                self.restore("上次做到一半被中斷了")
            else:   # 舊版留下、沒有完成記號的：辨識暫存與退回快照是整個資料夾搬進去的，搬回原位；其他丟掉
                for name, target in (("chunks", self.folder / "chunks"), ("undo", self.folder / "diarization" / "undo")):
                    if (self.backup / name).is_dir() and not target.exists():
                        target.parent.mkdir(parents=True, exist_ok=True)
                        os.rename(self.backup / name, target)
                shutil.rmtree(self.backup, ignore_errors=True)
            did = True
        return did

    def finish(self, data_dir=None):
        """做成了：舊的退回快照照原本整理的規矩作廢，收起來的東西刪掉。"""
        import meeting
        self.stop_journal()
        undo = self.backup / "undo"
        if undo.is_dir():
            target = self.folder / "diarization" / "undo"
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                os.rename(undo, target)
                meeting._drop_undo(self.folder, data_dir)
        shutil.rmtree(self.backup, ignore_errors=True)


def has_redo_leftover(folder):
    return (Path(folder) / RedoAsr.DIR).exists() or (Path(folder) / RedoAsr.TMP).exists()


def drop_asr_cache(folder):
    """刪掉這一場 chunks/ 裡每一小段的辨識結果（拿著鎖時才呼叫）。會議中解好的結果（live/asr）不用刪：
    它的鑰匙含提示，詞變了自然不會重用。整理結果的快取（summary/）也不用刪：鑰匙含文字，字變了才重整。回傳刪了幾個。"""
    n = 0
    chunks = Path(folder) / "chunks"
    if chunks.is_dir() and not chunks.is_symlink():
        for path in chunks.glob("*.json"):
            if path.is_file() and not path.is_symlink():
                path.unlink()
                n += 1
    return n


def _resummarize(args, folder):
    """只重整重點：鎖是 meeting_names.py 那一頭拿好交過來的（沒有交就自己拿，拿不到就結束碼 75）。"""
    import meeting_resummarize
    if args.lock_fd is not None:
        lock = meeting_resummarize.adopt_lock(args.lock_fd)
    else:
        lock = acquire_folder_lock(folder)
        if lock is None:
            print("另一個整理行程正在處理這一場，這次不重複跑", file=sys.stderr)
            return BUSY_EXIT
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:
        subprocess.Popen(["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass
    data_dir = prepare_environment(args.data_dir)
    import meeting
    say = lambda m: print(m, flush=True)
    try:
        meeting_resummarize.run(folder, data_dir, models=meeting.LocalModels(progress=say), progress=say, kind=args.kind,
                                log_offset=_log_offset())
    except Exception:
        return 1
    finally:
        lock.close()
    return 0


def _log_offset():
    """標準輸出是 process.log（App 把整理行程的輸出接到那裡）時，這一輪從第幾個位元組開始；不是一般檔案就 None。"""
    try:
        sys.stdout.flush()
        st = os.fstat(sys.stdout.fileno())
    except (OSError, ValueError, AttributeError):
        return None
    import stat
    return st.st_size if stat.S_ISREG(st.st_mode) else None


def _run(args, folder, data_dir):
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    try:  # 跑的時候不讓電腦閒置睡著
        subprocess.Popen(["/usr/bin/caffeinate", "-i", "-w", str(os.getpid())], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError:
        pass
    import meeting
    import meeting_speakers
    import meeting_voices
    from personal import load_profile
    say = lambda m: print(m, flush=True)
    models = meeting.LocalModels(progress=say)
    diarize = None if args.no_speakers else meeting_speakers.FluidAudioRunner()
    voices = None
    profile = load_profile(data_dir)
    try:   # 含聲音特徵、超過 24 小時的退回快照順手刪掉
        meeting_voices.prune_voice_snapshots(data_dir)
    except Exception:
        pass
    if diarize is not None:
        # 認人：自己的聲音特徵從資料目錄的口述錄音建立（沒有或過期才在這裡補建，不在口述引擎裡做）
        voices = meeting_voices.Voices(data_dir, my_name=profile.get("my_name"), voices_of=diarize.voices_of,
                                       tool_key=f"{meeting_speakers.TOOL_NAME} {meeting_speakers.TOOL_VERSION}",
                                       recognize=profile.get("recognize_voices", True), progress=say)
    process = meeting.process_session(folder, models=models, progress=say, summarize=not args.no_summary, kind=args.kind, diarize=diarize,
                                      voices=voices, auto_title=meeting.auto_title_enabled(profile))
    steps = "，".join(f"{k} {v} 秒" for k, v in process["steps"].items())
    print(f"完成：{steps}；最高記憶體約 {process['peak_rss_mb']} MB；失敗的塊 {len(process['failed_chunks'])}")
    print(f"會議記錄：{folder / '會議記錄.md'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
