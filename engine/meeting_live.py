"""會議中邊錄邊辨識（引擎那一半）。

錄音核心（Swift）照原本的方式寫 `<場次>/mic.wav`、`system.wav`（接著錄時是 `mic.1.wav`…），這裡直接讀
那些正在長大的檔，照會後整理一模一樣的切法逐步定塊、一次辨識一塊，結果寫進 `<場次>/live/`：

  live/asr/<條>-<編號>.json   一塊的 Whisper 原始結果＋重用鑰匙（只用溫度 0 解一次）
  live/transcript.jsonl       每塊定案的文字（給畫面看，不給會後用），往後加，(stem, index) 不重複
  live/state.json             每條做到哪、落後幾秒、模式、即時那一句

這個模組不綁定在哪個行程：LiveSession 只要一個辨識函式（測試可以換成假的）；EngineHost 把它接到口述引擎
（server.py）已載入的 Whisper 上，不呼叫 prepare()、不動口述的模型狀態。這一版不產生一行小結、不做聲音認人，
回傳格式照計畫保留 lines、people 欄位（一律空的）。

錄音檔一律唯讀打開（WavSource 用唯讀 memmap）；`live/` 寫不進去（唯讀、磁碟滿）就自己停下，錄音照常。
"""
import bisect
import json
import os
import sys
import threading
import weakref
import time
from datetime import datetime
from pathlib import Path

import meeting
import meeting_asr

API = 1   # 跟 server.py 的 MEETING_LIVE_API 對；對不上（App 換版但引擎還是舊的）就回停用

SR = meeting.SR
HOP = int(round(SR * meeting.HOP_S))
# 一塊要等聲音長到「上一刀 + 28 秒 + 1.5 秒」之後才能定：plan_chunks 每一刀只看到 pos+28 秒，
# 而且剩下不到 29.5 秒時會把整段當成最後一塊。超過這個長度，這一刀就跟整場錄完再切的一模一樣。
POWER_BLOCK_HOPS = 600
MAX_CATCHUP_HOPS = 6000   # 一步最多補算 10 分鐘的能量（當掉後接續一場長會議時，不讓一步卡住口述太久）

NOW_MAX_S = 12.0          # 即時那一句最多辨識最近幾秒
NOW_MIN_S = 2.0           # 沒定塊的尾巴至少要這麼長才值得辨識
NOW_INTERVAL_S = 5.0      # 正常時，即時那一句最快多久更新一次
NOW_MIN_NEW_S = 2.0       # 上次之後至少要多錄這麼多秒才再辨識
BEHIND_NOW_S = 8.0        # 落後時：只辨識最近 8 秒
BEHIND_NOW_INTERVAL_S = 8.0
SKIP_KEEP_S = 30.0        # 落後時：比「現在 − 30 秒」更舊的塊不辨識，標「會議中沒辨識」交給會後
LAG_LIMIT_S = 90.0
BEHIND_BUSY = 0.6
BEHIND_HOLD_S = 20.0
RECOVER_LAG_S = 45.0      # 正常時定塊本來就慢錄音約 2–30 秒（要等 29.5 秒才定），實測最大 39.7 秒，恢復線放在 45 秒
RECOVER_BUSY = 0.4
RECOVER_HOLD_S = 60.0
BUSY_WINDOW_S = 120.0
TARGET_BUSY = 0.35        # 即時那一句的節奏：引擎被會議占用的比例超過這個就放慢
MAX_FAILURES = 3          # 連續幾塊辨識出錯就關掉這一場的會議中辨識
NEW_LIMIT = 200           # 一次回傳最多幾筆新的逐字
NOW_TOKENS_PER_SECOND = 7
SESSION_IDLE_S = 90.0     # 這麼久沒收到 step（畫面當掉、stop 沒送到）就自動收掉這一場，放掉會議自己載的 Whisper
WATCH_INTERVAL_S = 5.0    # 上面那個檢查多久看一次（在引擎裡另一條只做簿記的執行緒）

NOTE_BEHIND = "電腦有點忙，先只顯示最新一句；結束後一樣會完整整理"
NOTE_STOPPED = "邊錄邊轉文字停了；錄音照常，結束後一樣會整理"
NOTE_UNREADABLE = "有一條錄音暫時讀不到，邊錄邊轉文字先跳過它；錄音照常，結束後一樣會整理"
NOTE_NOT_STARTED = "邊錄邊轉文字還沒開始或已經結束，要重新開始"


class LiveError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code


def stable_chunks(power, total_s):
    """已經可以定案的塊：照會後的 plan_chunks 切，丟掉「剩下的全部當最後一塊」那一塊。

    power 只放完整的 0.1 秒格（最後不滿一格的不放）。非最後一塊在錄音繼續長大後不會變（見測試）。"""
    return [c for c in meeting.plan_chunks(power, total_s) if c["cut"] != "end"]


def hop_power(audio):
    """完整的 0.1 秒格的平均功率；算法跟 meeting.energy_power 逐位元相同。"""
    import numpy as np
    n = len(audio) // HOP
    x = audio[:n * HOP].astype("float64")
    return (x.reshape(-1, HOP) ** 2).mean(axis=1) if n else np.zeros(0, dtype="float64")


def stream_stems(folder):
    """場次資料夾裡的每個錄音檔各算一條（mic、system、接著錄的 mic.1…），跟 meeting.find_tracks 用同一套檔名規則。"""
    stems = []
    for wav in sorted(Path(folder).glob("*.wav")):
        if wav.name.startswith((".", "_")):
            continue
        stems.append(wav.stem)
    return stems


def clock_text(wall):
    return datetime.fromtimestamp(wall).strftime("%H:%M:%S") if wall else None


# ---------------------------------------------------------------- 一條聲音

class Stream:
    def __init__(self, folder, stem):
        import numpy as np
        self.stem = stem
        self.path = Path(folder) / f"{stem}.wav"
        self.timeline = self.path.with_suffix(".timeline.jsonl")
        self.power = np.zeros(0, dtype="float64")
        self.frames = 0
        self.chunks = []           # 已定案的塊（plan_chunks 的格式）
        self.done = {}             # index -> 狀態：recognized / silent / skipped / failed
        self.anchors = []          # [(frame, wall)]
        self._anchor_frames = []
        self._timeline_pos = 0
        self._identity = None

    def _file_identity(self):
        st = self.path.stat()
        return (st.st_dev, st.st_ino)

    def refresh(self):
        """讀新長出來的聲音，更新能量與已定案的塊。檔案被換掉或變短就從頭算。回傳這次的 WavSource。"""
        import numpy as np
        identity = self._file_identity()
        src = meeting.WavSource(self.path)
        if self._identity is not None and (identity != self._identity or src.frames < self.frames):
            raise LiveError("recording_replaced", f"{self.stem} 錄音檔被換掉或變短")
        self._identity = identity
        if src._mem is not None:
            # 不是錄音核心寫的 16 kHz 單聲道 16-bit：WavSource 會整檔讀進記憶體，不能每一步都這樣讀
            raise LiveError("unsupported_audio", f"{self.stem} 不是會議錄音的格式")
        hops = min(src.frames // HOP, len(self.power) + MAX_CATCHUP_HOPS)
        have = len(self.power)
        if hops > have:
            parts = [self.power]
            for start in range(have, hops, POWER_BLOCK_HOPS):
                stop = min(hops, start + POWER_BLOCK_HOPS)
                parts.append(hop_power(src.read(start * HOP / SR, stop * HOP / SR)))
            self.power = np.concatenate(parts)
        self.frames = src.frames
        # 長度只算到能量算到的地方：當掉後接續時一次只補一段，切法照樣跟整場一致（見 stable_chunks）
        self.chunks = stable_chunks(self.power, len(self.power) * HOP / SR)
        self._read_timeline()
        return src

    def _read_timeline(self):
        """時間軸只會往後加：記住讀到哪，只解析新的完整行。"""
        try:
            with open(self.timeline, "rb") as f:
                f.seek(self._timeline_pos)
                data = f.read()
        except OSError:
            return
        end = data.rfind(b"\n")
        if end < 0:
            return
        self._timeline_pos += end + 1
        for line in data[:end].splitlines():
            try:
                row = json.loads(line)
                frame, wall = int(row["frame"]), float(row["wall"])
            except (ValueError, KeyError, TypeError):
                continue
            if self._anchor_frames and frame < self._anchor_frames[-1]:
                continue
            self.anchors.append((frame, wall))
            self._anchor_frames.append(frame)

    def wall_at(self, seconds):
        """檔案第幾秒 → 牆上時間（超過 30 秒的中斷不補靜音，所以要用時間軸的錨點換算）。"""
        if not self.anchors:
            return None
        frame = seconds * SR
        i = bisect.bisect_right(self._anchor_frames, frame) - 1
        f0, w0 = self.anchors[max(0, i)]
        return w0 + (frame - f0) / SR

    @property
    def seconds(self):
        return self.frames / SR

    def processed_end(self):
        """從頭連續處理完（辨識、靜音、跳過、失敗都算）的最後一塊的結尾秒數。"""
        end = 0.0
        for c in self.chunks:
            if c["index"] not in self.done:
                break
            end = c["end"]
        return end

    def uncommitted_start(self):
        """還沒定案那一段的開頭（最後一塊已定案的結尾）。"""
        return self.chunks[-1]["end"] if self.chunks else 0.0

    def pending(self):
        return [c for c in self.chunks if c["index"] not in self.done]


# ---------------------------------------------------------------- 一場會議

class LiveSession:
    """一場會議的會議中辨識。

    recognize(audio_float32, prompt, sample_len=None) -> mlx_whisper 的原始結果（只用溫度 0 解一次）
    prompt_fn() -> 這一場的辨識提示
    model_sig_fn() -> 辨識模型的身分（重用鑰匙的一部分）
    vocab：會議用詞與會議專用換字（meeting_vocab.MeetingVocab）；給畫面的每一句套換字表、換過的帶 heard（原本聽到的）。
      live/transcript.jsonl 存的仍是原本聽到的，會後整理照它自己的流程再換一次（同一張表、同一個結果）。
    每次 step 最多做一件辨識（一塊或即時那一句），其餘都是讀檔與簿記。
    """

    def __init__(self, folder, recognize, prompt_fn=lambda: "", model_sig_fn=lambda: "unknown", options=None,
                 clock=time.monotonic, wall=time.time, vocab=None):
        self.folder = Path(folder)
        self.vocab = vocab
        self.recognize = recognize
        self.prompt_fn = prompt_fn
        self.model_sig_fn = model_sig_fn
        options = options or {}
        self.lag_limit = float(options.get("lag_limit_s") or LAG_LIMIT_S)
        self.clock = clock
        self.wall = wall
        self.streams = {}
        self.mode = "normal"
        self.off = None             # 停下來的原因 {"code","message"}；停了就不再做事
        self._mode_since = None     # 進入「該換模式」條件的時間
        self.busy = []              # [(結束時間, 花了幾秒)]
        self.started = clock()
        self.now = None
        self._now_at = None         # 上次做即時那一句的時間
        self._now_end = {}          # 每條上次即時那一句辨識到的檔案秒數
        self.failures = 0
        self.unreadable = {}        # 每條連續幾步讀不了（被換掉、格式不對）
        self.load_fn = None         # 辨識前要先載模型時呼叫；回傳 True 代表這一步花在載入上（EngineHost 會設）
        self.seq = 0
        self.stats = {"decodes": 0, "now_decodes": 0, "reused": 0, "silent": 0, "skipped": 0, "failed": 0}
        self._resume()

    # ------------------------------------------------ 檔案

    @property
    def live(self):
        return meeting_asr.live_dir(self.folder)

    def _resume(self):
        """從 live/ 接續：transcript.jsonl 有的塊就算做過了（最後半截行略過）。"""
        path = self.live / "transcript.jsonl"
        try:
            raw = path.read_bytes()
        except OSError:
            raw = b""
        self._torn_tail = bool(raw) and not raw.endswith(b"\n")
        for line in raw.split(b"\n"):
            try:
                row = json.loads(line)
                stem, index = row["stem"], int(row["index"])
            except (ValueError, KeyError, TypeError):
                continue
            stream = self._stream(stem)
            stream.done.setdefault(index, row.get("status") or "recognized")
            self.seq = max(self.seq, int(row.get("seq") or 0))
        state = meeting.read_json(self.live / "state.json", {}) or {}
        if isinstance(state.get("now"), dict):
            self.now = state["now"]

    def _stream(self, stem):
        if stem not in self.streams:
            self.streams[stem] = Stream(self.folder, stem)
        return self.streams[stem]

    def _append(self, row):
        """往 transcript.jsonl 加一行。上次當掉留下的半截行先補一個換行，新的一行不會黏在它後面。"""
        meeting_asr.ensure_live_dir(self.folder)
        path = self.live / "transcript.jsonl"
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, meeting_asr.LIVE_FILE_MODE)
        try:
            data = (b"\n" if self._torn_tail else b"") + (json.dumps(row, ensure_ascii=False) + "\n").encode("utf-8")
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view):]
            self._torn_tail = False
        finally:
            os.close(fd)

    def _write_state(self):
        meeting_asr.ensure_live_dir(self.folder)
        meeting_asr.write_private(self.live / "state.json", {
            "version": 1, "api": API, "mode": "off" if self.off else self.mode, "off": self.off,
            "updated": round(self.wall(), 3), "cursor": self.seq, "now": self.now,
            "streams": {s.stem: {"seconds": round(s.seconds, 2), "processed": round(s.processed_end(), 2),
                                  "chunks": len(s.chunks), "done": len(s.done)} for s in self.streams.values()}})

    # ------------------------------------------------ 簿記

    def _busy_ratio(self):
        now = self.clock()
        self.busy = [(t, d) for t, d in self.busy if now - t < BUSY_WINDOW_S]
        span = min(BUSY_WINDOW_S, max(1.0, now - self.started))
        return min(1.0, sum(d for _, d in self.busy) / span)

    def lags(self):
        return {s.stem: round(max(0.0, s.seconds - s.processed_end()), 1) for s in self.streams.values() if s.frames}

    def _update_mode(self, lag, busy):
        now = self.clock()
        worst = max(lag.values() or [0.0])
        if self.mode == "normal":
            want = worst > self.lag_limit or busy > BEHIND_BUSY
            hold = BEHIND_HOLD_S
        else:
            want = worst < RECOVER_LAG_S and busy < RECOVER_BUSY
            hold = RECOVER_HOLD_S
        if not want:
            self._mode_since = None
            return
        if self._mode_since is None:
            self._mode_since = now
        if now - self._mode_since >= hold:
            self.mode = "behind" if self.mode == "normal" else "normal"
            self._mode_since = None

    # ------------------------------------------------ 工作

    def _refresh(self):
        sources = {}
        for stem in stream_stems(self.folder):
            stream = self._stream(stem)
            try:
                sources[stem] = stream.refresh()
                self.unreadable.pop(stem, None)
            except Exception as exc:
                if not isinstance(exc, LiveError) and _header_pending(stream.path):
                    # 檔剛建立、標頭還沒寫完：這一輪先略過這一條，不算讀不到
                    self.stats["read_retries"] = self.stats.get("read_retries", 0) + 1
                    continue
                # 這一條讀不了（格式不對、不是 RIFF、內容是垃圾、被換掉）：先跳過這一條、畫面帶一句說明；
                # 連續 MAX_FAILURES 步都這樣就停下這一場
                code = exc.code if isinstance(exc, LiveError) else "unreadable_audio"
                self.stats.setdefault("stream_errors", {})[stem] = code
                self.unreadable[stem] = self.unreadable.get(stem, 0) + 1
                if self.unreadable[stem] >= MAX_FAILURES and not self.off:
                    why = str(exc) if isinstance(exc, LiveError) else f"{stem} 讀不懂"
                    self.off = {"code": "recording_unreadable", "message": f"邊錄邊轉文字連續 {self.unreadable[stem]} 次讀不到錄音檔（{why}）"}
        return sources

    def _record(self, stream, item, status, text="", extra=None):
        self.seq += 1
        row = {"seq": self.seq, "stem": stream.stem, "index": item["index"], "start": item["start"], "end": item["end"],
               "wall": clock_text(stream.wall_at(item["start"])), "status": status, "text": text}
        if extra:
            row.update(extra)
        self._append(row)
        stream.done[item["index"]] = status
        return row

    def _filtered_text(self, raw, audio, level, prompt):
        segments = [s for s in raw.get("segments") or [] if s not in meeting_asr.failing_segments([s])]
        silent_db = max(-60.0, level["floor_db"] + level["gain_db"] + 6.0)
        kept, _ = meeting.filter_segments(segments, audio, prompt=prompt, silent_below_db=silent_db)
        return meeting.join_text([k["text"] for k in kept])

    def _commit(self, stream, src, item):
        """辨識一塊（已定案），存原始結果與鑰匙，加一行逐字。"""
        floor = meeting.noise_floor_db(stream.power)
        raw_audio = src.read(item["start"], item["end"])
        audio, level = meeting.normalize_chunk(raw_audio, floor) if len(raw_audio) >= SR * 0.3 else (raw_audio, {"silent": True})
        if level["silent"]:
            self.stats["silent"] += 1
            return self._record(stream, item, "silent"), False
        prompt = self.prompt_fn()
        parts = meeting_asr.key_parts(item, raw_audio, prompt, self.model_sig_fn())
        key = meeting_asr.key_of(parts)
        cached = meeting_asr.read_live_asr(self.folder, stream.stem, item["index"])
        decoded = False
        if cached and cached.get("key") == key and meeting_asr.digest_ok(cached):
            raw = cached["raw"]
            self.stats["reused"] += 1
        else:
            try:
                raw = meeting_asr.slim_result(self.recognize(audio, prompt))
            except Exception as exc:   # 一塊壞掉不拖垮整場；會後照樣會辨識這一塊
                self.failures += 1
                self.stats["failed"] += 1
                if self.failures >= MAX_FAILURES:
                    self.off = {"code": "recognize_failed", "message": f"邊錄邊轉文字連續 {self.failures} 塊轉不出來：{type(exc).__name__}"}
                return self._record(stream, item, "failed", extra={"error": type(exc).__name__}), True
            decoded = True
            self.stats["decodes"] += 1
            meeting_asr.write_live_asr(self.folder, stream.stem, item["index"], {
                "key": key, "parts": parts, "stem": stream.stem, "index": item["index"], "start": item["start"], "end": item["end"],
                "cut": item["cut"], "gain_db": level["gain_db"], "needs_retry": meeting_asr.needs_retry(raw),
                "temperature": [0.0], "raw": raw})
        self.failures = 0
        text = self._filtered_text(raw, audio, level, prompt)
        return self._record(stream, item, "recognized", text), decoded

    def _skip_old(self):
        """落後時：比「現在 − 30 秒」更舊、還沒做的塊標成會議中沒辨識（會後會補）。"""
        for stream in self.streams.values():
            for item in stream.pending():
                if item["end"] < stream.seconds - SKIP_KEEP_S:
                    self.stats["skipped"] += 1
                    self._record(stream, item, "skipped")

    def _load(self):
        """要辨識之前先確定模型在：這一步花在載入上就回 True。載入失敗跟辨識失敗算在一起（連續三次就停下）。"""
        if self.load_fn is None:
            return False
        try:
            return bool(self.load_fn())
        except Exception as exc:
            self.failures += 1
            self.stats["failed"] += 1
            if self.failures >= MAX_FAILURES:
                self.off = {"code": "recognize_failed", "message": f"邊錄邊轉文字連續 {self.failures} 次載入辨識模型失敗：{type(exc).__name__}"}
            return True

    def _now_due(self, busy):
        interval = BEHIND_NOW_INTERVAL_S if self.mode == "behind" else NOW_INTERVAL_S
        if self._now_at is None:
            return True
        elapsed = self.clock() - self._now_at
        if busy > TARGET_BUSY and self.mode == "normal":
            interval *= busy / TARGET_BUSY
        return elapsed >= interval

    def _now_candidate(self, sources):
        """即時那一句：沒定案的尾巴裡、最近幾秒比較大聲的那一條。"""
        import numpy as np
        span = BEHIND_NOW_S if self.mode == "behind" else NOW_MAX_S
        best = None
        for stem, src in sources.items():
            stream = self.streams[stem]
            end = stream.seconds
            start = max(stream.uncommitted_start(), end - span)
            if end - start < NOW_MIN_S or end - self._now_end.get(stem, 0.0) < NOW_MIN_NEW_S:
                continue
            recent = stream.power[max(0, int(start / meeting.HOP_S)):]
            if not len(recent):
                continue
            loud = float(np.percentile(meeting.to_db(recent), 95)) if len(recent) else -120.0
            if best is None or loud > best[0]:
                best = (loud, stem, start, end)
        return best

    def _do_now(self, sources, candidate):
        _, stem, start, end = candidate
        stream = self.streams[stem]
        self._now_at = self.clock()
        self._now_end[stem] = end
        floor = meeting.noise_floor_db(stream.power)
        audio, level = meeting.normalize_chunk(sources[stem].read(start, end), floor)
        if level["silent"]:
            return False
        prompt = self.prompt_fn()
        budget = int((end - start) * NOW_TOKENS_PER_SECOND) + 16
        try:
            raw = self.recognize(audio, prompt, sample_len=budget)
        except Exception:
            self.stats["failed"] += 1
            return True
        self.stats["now_decodes"] += 1
        text = self._filtered_text(raw, audio, level, prompt)
        if text:
            self.now = {"stem": stem, "start": round(start, 2), "end": round(end, 2),
                        "wall": clock_text(stream.wall_at(end)), "text": text}
        return True

    def step(self, allow=None, since=None):
        """做一件事：先定案的塊（舊的先），沒有就更新即時那一句。回傳給畫面的差量（見 docs/MEETING.md）。"""
        if self.off:
            return self.report("idle", since)
        started = self.clock()
        did = "idle"
        try:
            sources = self._refresh()
            busy = self._busy_ratio()
            self._update_mode(self.lags(), busy)
            if self.mode == "behind":
                self._skip_old()
            pending = sorted(((item["start"], stem, item) for stem in sources for item in self.streams[stem].pending()),
                             key=lambda row: (row[0], row[1]))
            # 正常時先定塊（舊的先），都做完了才更新即時那一句；落後時即時那一句優先
            candidate = None
            if self._now_due(busy) and (not pending or self.mode == "behind"):
                candidate = self._now_candidate(sources)
            if self.off:
                pass
            elif (candidate or pending) and self._load():
                # 模型要冷載：這一步只載入、不辨識，口述最多等「載入」或「辨識一塊」其中一件，不會兩件疊在一起
                did = "load"
            elif candidate:
                did = "now" if self._do_now(sources, candidate) else "idle"
            elif pending:
                _, stem, item = pending[0]
                self._commit(self.streams[stem], sources[stem], item)
                did = "commit"
            self._write_state()
        except OSError as exc:
            # live/ 寫不進去（唯讀、磁碟滿）：會議中辨識自己停下，錄音交給錄音核心原本的磁碟檢查
            self.off = {"code": "write_failed", "message": f"邊錄邊轉文字的檔案寫不進去：{exc.strerror or type(exc).__name__}"}
        self.busy.append((self.clock(), self.clock() - started))
        return self.report(did, since)

    def next_in(self):
        if self.off:
            return None
        if any(s.pending() for s in self.streams.values()):
            return 0.0
        interval = BEHIND_NOW_INTERVAL_S if self.mode == "behind" else NOW_INTERVAL_S
        if self._now_at is None:
            return 1.0
        return round(max(1.0, interval - (self.clock() - self._now_at)), 1)

    def entries_since(self, since):
        if since is None:
            return []
        try:
            raw = (self.live / "transcript.jsonl").read_bytes()
        except OSError:
            return []
        out = []
        since = int(since)
        for line in raw.split(b"\n"):
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if isinstance(row, dict) and int(row.get("seq") or 0) > since:
                out.append(self._shown({k: row.get(k) for k in ("seq", "stem", "index", "start", "end", "wall", "status", "text")}))
        return out[:NEW_LIMIT]

    def _shown(self, row):
        """給畫面的一句：套會議專用換字（跟會後整理同一張表），換過的多一個 heard。沒有換字表或沒換到就原樣。"""
        if row is None or self.vocab is None or not getattr(self.vocab, "replacements", None) or not isinstance(row.get("text"), str):
            return row
        out, hits = self.vocab.apply(row["text"])
        return {**row, "text": out, "heard": row["text"]} if hits else row

    def report(self, did, since=None):
        """since＝畫面手上最後一筆逐字的 seq（第一次給 0）；回傳之後新增的逐字，cursor 是下一次要帶的值。"""
        new = self.entries_since(since)
        cursor = new[-1]["seq"] if new else (int(since or 0) if since is not None else self.seq)
        mode = "off" if self.off else self.mode
        if self.off:
            note = NOTE_STOPPED
        elif self.unreadable:
            note = NOTE_UNREADABLE
        else:
            note = NOTE_BEHIND if self.mode == "behind" else None
        return {"did": did, "yielded": None, "mode": mode, "note": note,
                "lag_s": self.lags(), "busy_ratio": round(self._busy_ratio(), 3), "next_in_s": self.next_in(),
                "cursor": cursor, "new": {"transcript": new, "lines": [], "now": self._shown(self.now), "people": []},
                "stats": dict(self.stats), "error": self.off, "disabled": bool(self.off)}

    def stop(self):
        """錄音停了：只記下做到哪，不再辨識（剩下的交給會後整理）。不讀新的聲音，免得拖到錄音收尾。"""
        try:
            self._write_state()
        except OSError:
            pass
        return {"stopped": True, "committed": {s.stem: round(s.processed_end(), 2) for s in self.streams.values()},
                "lines": 0, "stats": dict(self.stats)}


# ---------------------------------------------------------------- 接到口述引擎

def _header_pending(path):
    """錄音檔還沒寫完 WAV 標頭（不到 44 位元組，或還不存在）：剛開始錄，等一下就好。"""
    try:
        return Path(path).stat().st_size < 44
    except OSError:
        return True


def _weak(model):
    """只記住「哪一份是會議自己載的」，不抓著它（放不放交給 ModelHolder 與口述的閒置釋放）。"""
    try:
        return weakref.ref(model)
    except TypeError:   # 測試用的假模型（字串之類）不能弱參照
        return lambda: model


def _random_key():
    """主執行緒現在的 MLX 亂數鑰匙（兩個 32 位元整數）。"""
    import mlx.core as mx
    hi, lo = (int(x) for x in mx.random.state[0].tolist())
    return (hi << 32) | lo


def load_whisper_keep_rng(path):
    """把 Whisper 載進 mlx_whisper 的 ModelHolder，載完把主執行緒的亂數鑰匙放回載之前的值。

    建模型時的初始化會用掉亂數；不放回去，就會改到口述邊說邊辨識「升溫重試」用的那一份，固定種子下口述就不再一字不差。
    mx.random.state 不能直接設值，但 mx.random.seed(n) 設的鑰匙正好是 [n 的高 32 位元, 低 32 位元]，所以用 seed 放回去。
    （不能改在別的執行緒載：MLX 的串流每條執行緒各一份，在別條執行緒建的模型回到主執行緒解碼會報「no Stream in current thread」。）
    會議自己辨識只用溫度 0，不取樣、不用亂數。"""
    import mlx.core as mx
    from mlx_whisper.transcribe import ModelHolder
    key = _random_key()
    try:
        model = ModelHolder.get_model(str(path), mx.float16)
        mx.eval(model.parameters())
    finally:
        mx.random.seed(key)
    return model


class EngineHost:
    """把 LiveSession 接到口述引擎（server.Engine）上。

    - 辨識直接用 mlx_whisper 的 ModelHolder 拿已載入的模型，不呼叫 engine.prepare()（prepare 會把口述剛用過的
      補標點與待命模型放掉）。沒載入時由 load_whisper_keep_rng 載（載完把口述的亂數鑰匙放回去），而且自己算一步。
    - 不改 engine 的 active_role、standby、resident、stream、idle_policy。
    - 例外一律由 server.py 的轉接函式接住，當成結果回傳，不會進到會讓引擎放掉模型的地方。
    - 一次只有一場：start 帶另一個資料夾就先收掉前一場；沒 start（或已 stop、已逾時）的 step 回 not_started。
    - 看門執行緒：每 5 秒看一次，超過 90 秒沒收到 step 就收掉這一場，放掉會議自己載的 Whisper。它只做簿記與
      放掉 Python 參照，不呼叫 MLX、不碰口述的閒置計時；主執行緒正在跑會議指令時它不動（同一把鎖）。
    """

    def __init__(self, engine, server_module, clock=time.monotonic):
        self.engine = engine
        self.server = server_module
        self.session = None
        self.asr_loads = 0
        self.expired = 0
        self._model_sig = None
        self._own_model = None      # 會議自己載的那一份 Whisper 的弱參照（放掉時只放這一份；不抓著它）
        self._watching = False      # 看門執行緒在不在（只在鎖裡讀寫）
        self._streaming = False     # 上次檢查時口述是不是在串流（看到它結束的那一刻重新起算）
        self._touched = None
        self._expired_folder = None
        self._lock = threading.RLock()
        self._watcher = None
        self.clock = clock

    # 場次資料夾只能在引擎資料目錄的 meetings/ 底下：會議中辨識不會往任意路徑寫東西。
    def _folder(self, args, must_exist=True):
        value = args.get("folder")
        if not isinstance(value, str) or not value.strip():
            raise LiveError("folder", "folder 需要場次資料夾的絕對路徑")
        folder = Path(value).expanduser()
        if not folder.is_absolute():
            raise LiveError("folder", "folder 需要絕對路徑")
        folder = folder.resolve()
        root = (Path(self.engine.registry.data_dir).expanduser() / "meetings").resolve()
        if root not in folder.parents:
            raise LiveError("folder", "這不是原聲的會議場次資料夾")
        if must_exist and not folder.exists():
            raise LiveError("folder_missing", "場次資料夾不見了")
        if must_exist and not folder.is_dir():
            raise LiveError("folder", "這不是原聲的會議場次資料夾")
        return folder

    def _model_path(self):
        return str(self.engine.registry.local_path("ownvoice.asr"))

    def model_signature(self):
        if self._model_sig is None:
            self._model_sig = meeting_asr.model_signature(self._model_path())
        return self._model_sig

    def _holder(self):
        module = sys.modules.get("mlx_whisper.transcribe")
        return getattr(module, "ModelHolder", None)

    def load_if_needed(self):
        """辨識前確認 Whisper 在 ModelHolder 裡；不在就載（另一條執行緒），回傳 True 代表這次有載。"""
        import mlx.core as mx
        path = self._model_path()
        if self.engine.resource_optimization:
            from resource_policy import CACHE_LIMIT_BYTES
            mx.set_cache_limit(CACHE_LIMIT_BYTES)   # 跟口述 prepare 設的同一個上限
        from mlx_whisper.transcribe import ModelHolder
        if ModelHolder.model is not None and ModelHolder.model_path == path:
            return False
        self._own_model = _weak(load_whisper_keep_rng(path))
        self.asr_loads += 1
        return True

    def recognize(self, audio, prompt, sample_len=None):
        self.load_if_needed()   # 正常情況上一步已經載好；這裡保證不會在主執行緒裡冷載
        extra = {"temperature": (0.0,)}
        if sample_len:
            extra["sample_len"] = int(sample_len)
        return meeting_asr.decode(self._model_path(), audio, prompt, **extra)

    def _vocab(self):
        """會議用詞與會議專用換字（資料目錄的 meeting-terms.json）；讀不到就沒有，不讓這一場開不起來。"""
        try:
            import meeting_vocab
            return meeting_vocab.from_engine(self.engine)
        except Exception:
            return None

    def _prompt(self, folder):
        terms = meeting.read_terms(folder)
        return lambda: meeting_asr.build_prompt(self.engine, terms, count_tokens=self.server.whisper_token_counter())

    # ------------------------------------------------ 一次只有一場

    def _close(self):
        """收掉現在這一場（不放模型）。回傳 LiveSession.stop() 的結果。"""
        session, self.session = self.session, None
        return session.stop() if session is not None else None

    def _touch(self):
        """收到這一場的指令（呼叫時已經拿著鎖）。看門執行緒沒在跑就開一條；「在不在」只在鎖裡判斷，
        不會有「看門執行緒剛決定結束、新的 start 以為它還在」的空檔。"""
        self._touched = self.clock()
        if not self._watching:
            self._watching = True
            self._watcher = threading.Thread(target=self._watch, name="meeting-live-watch", daemon=True)
            self._watcher.start()

    def start(self, args):
        with self._lock:
            try:
                folder = self._folder(args)
                if self.session is not None and self.session.folder != folder:
                    self._close()   # 換了一場：前一場記下做到哪就收掉，不再跟新的一場輪流用
                if self.session is None:
                    self.engine.registry.local_path("ownvoice.asr")   # 沒下載模型就直接回停用，不要每塊都失敗
                    self.session = LiveSession(folder, self.recognize, self._prompt(folder), self.model_signature,
                                               args.get("options") or {}, vocab=self._vocab())
                    self.session.load_fn = self.load_if_needed
            except FileNotFoundError:
                return {"enabled": False, "disabled": True, "reason": "model_missing", "resumed": {}}
            except LiveError as exc:
                return {"enabled": False, "disabled": True, "reason": exc.code, "error": {"code": exc.code, "message": str(exc)}, "resumed": {}}
            session = self.session
            self._expired_folder = None
            self._touch()
            try:
                session._refresh()
            except (OSError, LiveError, ValueError):
                pass
            return {"enabled": not session.off, "disabled": bool(session.off), "reason": session.off and session.off["code"],
                    "api": API, "resumed": {s.stem: round(s.processed_end(), 2) for s in session.streams.values()}}

    def step(self, args):
        with self._lock:
            try:
                folder = self._folder(args)
            except LiveError as exc:
                return {"did": "idle", "yielded": None, "mode": "off", "disabled": True, "error": {"code": exc.code, "message": str(exc)}}
            if self.session is None or self.session.folder != folder:
                # 沒 start、已經 stop、或逾時被收掉：不自己開場次（不然遲到的 step 會把 Whisper 又留下來）
                reason = "timed_out" if self._expired_folder == folder else "not_started"
                return {"did": "idle", "yielded": None, "mode": "off", "reason": reason, "note": NOTE_NOT_STARTED,
                        "disabled": False, "error": None, "next_in_s": None}
            self._touch()
            result = self.session.step(args.get("allow"), args.get("since"))
            result["stats"]["asr_loads"] = self.asr_loads
            return result

    def stop(self, args):
        with self._lock:
            try:
                folder = self._folder(args, must_exist=False)   # 資料夾被刪了也要能收掉
            except LiveError as exc:
                return {"stopped": False, "error": {"code": exc.code, "message": str(exc)}}
            result = {"stopped": True, "committed": {}, "lines": 0}
            if self.session is not None and self.session.folder == folder:
                result = self._close()
            if self.session is None:
                result["asr_released"] = self._release_asr()
            else:
                result["asr_released"] = False   # 停的是別場（舊的）：現在這一場還要用 Whisper
            return result

    def _release_asr(self):
        """會議結束：Whisper 是會議自己載的（口述沒在用）就放掉；口述在用的交給原本的閒置釋放。
        不管放不放，會議這邊都不再記著那一份（之前記著強參照，口述閒置釋放之後還占約 1.5 GB）。"""
        engine = self.engine
        self._own_model = None
        if engine.stream is not None or engine.active_role == "ownvoice.asr":
            return False
        holder = self._holder()
        if holder is None or holder.model is None:
            return False
        holder.model = None
        holder.model_path = None
        self._own_model = None
        import gc
        gc.collect()
        if "mlx.core" in sys.modules:
            import mlx.core as mx
            mx.synchronize()
            mx.clear_cache()
        return True

    # ------------------------------------------------ 看門

    def _drop_own_model(self):
        """只放掉會議自己載的那一份，而且口述沒在用（沒在串流、現在的角色不是辨識）。只放 Python 參照，不呼叫 MLX。"""
        holder = self._holder()
        ref, self._own_model = self._own_model, None
        own = ref() if ref is not None else None
        if holder is None or own is None or holder.model is not own:
            return False
        if self.engine.stream is not None or self.engine.active_role == "ownvoice.asr":
            return False
        holder.model = None
        holder.model_path = None
        return True

    def expire_if_idle(self):
        """超過 SESSION_IDLE_S 沒有 step 就收掉這一場。回傳是否收了。看門執行緒呼叫；測試可以直接呼叫。"""
        if not self._lock.acquire(blocking=False):
            return False   # 主執行緒正在跑會議指令：那就代表還有 step，不用收
        try:
            if self.session is None or self._touched is None:
                return False
            # 只有口述串流正在進行時暫停（畫面在口述時本來就不送 step）。看到串流結束的那一刻起算 90 秒；
            # 口述的閒置釋放、整段口述做完都不再延長。看門執行緒每 5 秒看一次，所以串流結束後最早 90、最晚約 100 秒收。
            if self.engine.stream is not None:
                self._streaming = True
                self._touched = self.clock()
            elif self._streaming:
                self._streaming = False
                self._touched = self.clock()
            if self.clock() - self._touched < SESSION_IDLE_S:
                return False
            self._expired_folder = self.session.folder
            self._close()
            self.expired += 1
            self._drop_own_model()
            return True
        finally:
            self._lock.release()

    def _watch(self):
        while True:
            time.sleep(WATCH_INTERVAL_S)
            self.expire_if_idle()
            with self._lock:   # 要不要結束在鎖裡決定：跟 start 的 _touch 不會錯開
                if self.session is None:
                    self._watching = False
                    return
