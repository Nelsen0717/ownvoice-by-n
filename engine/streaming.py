"""邊說邊辨識：錄音檔還在寫的時候，就在停頓處切段、先辨識、先整理。

使用者停下來時，只剩最後一小段要辨識，不用從頭等整段。

切段規則（2026-11-10 用 148 段真實口述量過）：
  0.3 秒窗、每 0.1 秒算一次能量；門檻取「目前為止 10 百分位與 90 百分位的中點」，
  或低於「沒有聽到聲音」的 −45 dBFS 也算安靜。
  這段滿 8 秒、而且已經連續安靜 0.6 秒，就在安靜的尾端切。
  滿 25 秒還沒遇到停頓就硬切：改在最後 5 秒裡能量最低的那個窗的中間切，避免切在詞中間。
結尾段沒聲音就跳過；有聲音但不到 1 秒（停頓後只講一兩個字），跟前一段的音訊接起來重新辨識，
取代前一段的文字與整理，不讓最後幾個字不見。

這個模組不載入任何模型：辨識與整理由呼叫端（server.Engine）傳進來，測試可以換成假的。
錄音檔由 AVAudioRecorder 一邊寫一邊讀：標頭裡的長度在錄音中不可信，
所以自己解析 RIFF 區塊找到 data 的起點，每次讀到檔尾（對齊取樣框）為止。
"""
import math
import os
import struct

from audio_gate import SILENCE_RMS_DBFS, speech_energy

WINDOW_SECONDS = 0.3
HOP_SECONDS = 0.1
MIN_SEGMENT_SECONDS = 8.0
PAUSE_SECONDS = 0.6
MAX_SEGMENT_SECONDS = 25.0
HARD_CUT_LOOKBACK_SECONDS = 5.0
MIN_TAIL_SECONDS = 1.0
PROMPT_CONTEXT_CHARS = 100
ASR_SAMPLE_RATE = 16000
HEADER_PROBE_BYTES = 64 * 1024
MAX_SECONDS = 600


class StreamError(ValueError):
    """邊說邊辨識沒辦法繼續；App 會退回整段辨識，錄音檔不受影響。"""


def _empty():
    import numpy as np
    return np.zeros(0, dtype=np.float32)


def parse_wav_header(head):
    """解析 WAV 開頭的位元組。標頭還沒寫完回傳 None；格式不支援就丟 StreamError。

    AVAudioRecorder 寫的是 RIFF／JUNK(28)／fmt(16)／FLLR(4008)／data，data 從第 4096 位元組開始；
    這裡不假設固定位置，逐個區塊往下找。
    """
    if len(head) < 12:
        return None
    if head[:4] != b"RIFF" or head[8:12] != b"WAVE":
        raise StreamError("錄音檔不是 WAV 格式")
    pos, fmt = 12, None
    while True:
        if pos + 8 > len(head):
            if pos > HEADER_PROBE_BYTES - 8:
                raise StreamError("錄音檔標頭太長")
            return None
        chunk_id = head[pos:pos + 4]
        size = struct.unpack_from("<I", head, pos + 4)[0]
        body = pos + 8
        if chunk_id == b"fmt ":
            if size < 16:
                raise StreamError("錄音檔格式區塊不完整")
            if body + min(size, 40) > len(head):
                return None
            tag, channels, rate, _, align, bits = struct.unpack_from("<HHIIHH", head, body)
            if tag == 0xFFFE and size >= 40:
                tag = struct.unpack_from("<H", head, body + 24)[0]  # 子格式 GUID 的前兩個位元組
            if not ((tag == 1 and bits in (16, 24, 32)) or (tag == 3 and bits == 32)):
                raise StreamError("錄音檔格式不支援邊說邊辨識")
            if not (1 <= channels <= 8 and 8000 <= rate <= 192000 and align == channels * bits // 8):
                raise StreamError("錄音檔格式資訊不合理")
            fmt = {"format": "float" if tag == 3 else "pcm", "channels": channels,
                   "sample_rate": rate, "bits": bits, "block_align": align}
        elif chunk_id == b"data":
            if fmt is None:
                raise StreamError("錄音檔缺少格式區塊")
            return {**fmt, "data_offset": body, "data_size": size}
        pos = body + size + (size & 1)
        if pos > 1024 * 1024:
            raise StreamError("錄音檔找不到音訊區塊")


def decode_frames(raw, header):
    """把完整的取樣框轉成單聲道 float32（−1 到 1）。"""
    import numpy as np
    bits, channels = header["bits"], header["channels"]
    if header["format"] == "float":
        audio = np.frombuffer(raw, dtype="<f4").astype(np.float32)
    elif bits == 16:
        audio = np.frombuffer(raw, dtype="<i2").astype(np.float32) / 32768.0
    elif bits == 32:
        audio = (np.frombuffer(raw, dtype="<i4").astype(np.float64) / 2147483648.0).astype(np.float32)
    else:  # 24 bit
        b = np.frombuffer(raw, dtype=np.uint8).reshape(-1, 3).astype(np.int32)
        value = b[:, 0] | (b[:, 1] << 8) | (b[:, 2] << 16)
        value = np.where(value >= 1 << 23, value - (1 << 24), value)
        audio = (value / float(1 << 23)).astype(np.float32)
    if channels > 1:
        audio = audio.reshape(-1, channels).mean(axis=1).astype(np.float32)
    if not np.isfinite(audio).all():
        raise StreamError("錄音包含無效數值")
    return audio


class GrowingWav:
    """一邊被寫、一邊被讀的 WAV。每次只讀上次之後新增、而且已經完整的取樣框。"""

    ANCHOR_BYTES = 256

    def __init__(self, path):
        self.path = str(path)
        self.header = None
        self.position = None
        self.frames_read = 0
        self.identity = None   # (st_dev, st_ino)：同一個路徑被換成別的檔就認得出來
        self.anchor = b""      # 最後讀到的幾個位元組：檔案被截短又長回來時會對不上

    def changed(self):
        """回傳檔案身分改變的原因（換了檔、變短、已讀過的內容被改寫），沒變回 None。"""
        try:
            info = os.stat(self.path)
        except FileNotFoundError:
            return "missing"
        if self.identity is not None and (info.st_dev, info.st_ino) != self.identity:
            return "replaced"
        if self.position is not None and info.st_size < self.position:
            return "shorter"
        if self.anchor:
            with open(self.path, "rb") as handle:
                handle.seek(self.position - len(self.anchor))
                if handle.read(len(self.anchor)) != self.anchor:
                    return "rewritten"
        return None

    @property
    def sample_rate(self):
        return self.header["sample_rate"] if self.header else None

    def read_new(self, final=False):
        reason = self.changed() if self.identity is not None else None
        if reason:
            # 從舊位置接著讀會把兩段不同的錄音混在一起；這次改走整段辨識。
            raise StreamError(f"錄音檔在錄音中改變（{reason}）")
        with open(self.path, "rb") as handle:
            if self.identity is None:
                info = os.fstat(handle.fileno())
                self.identity = (info.st_dev, info.st_ino)
            if self.header is None:
                self.header = parse_wav_header(handle.read(HEADER_PROBE_BYTES))
                if self.header is None:
                    if final:
                        raise StreamError("錄音檔沒有可讀的音訊")
                    return _empty()
                self.position = self.header["data_offset"]
            elif final:
                # 停止後 AVAudioRecorder 會補寫標頭；音訊起點變了就不能再接著讀。
                handle.seek(0)
                latest = parse_wav_header(handle.read(HEADER_PROBE_BYTES))
                if latest is None or latest["data_offset"] != self.header["data_offset"] or \
                        latest["block_align"] != self.header["block_align"]:
                    raise StreamError("錄音檔標頭在錄音中改變")
                self.header = {**self.header, "data_size": latest["data_size"]}
            handle.seek(0, 2)
            # 一律讀到檔尾：錄音中標頭的資料長度還沒寫，停止後補寫的長度也可能比實際短或長，都不採信。
            end = handle.tell()
            align = self.header["block_align"]
            usable = max(0, end - self.position)
            usable -= usable % align
            if not usable:
                return _empty()
            handle.seek(self.position)
            raw = handle.read(usable)
        raw = raw[:len(raw) - len(raw) % align]
        self.position += len(raw)
        self.anchor = (self.anchor + raw)[-self.ANCHOR_BYTES:]
        self.frames_read += len(raw) // align
        if self.frames_read > MAX_SECONDS * self.header["sample_rate"]:
            raise StreamError(f"錄音超過 {MAX_SECONDS} 秒")
        return decode_frames(raw, self.header)


def _dbfs(frame):
    import numpy as np
    value = float(np.sqrt(np.mean(frame.astype(np.float64) ** 2))) if len(frame) else 0.0
    return 20 * math.log10(max(value, 1e-9))


class Segmenter:
    """餵進新的音訊，吐出已經可以切下來的段落。時間都以「整段錄音的第幾個取樣」計。"""

    def __init__(self, sample_rate, min_segment=MIN_SEGMENT_SECONDS, pause=PAUSE_SECONDS,
                 max_segment=MAX_SEGMENT_SECONDS, lookback=HARD_CUT_LOOKBACK_SECONDS):
        self.sample_rate = int(sample_rate)
        self.window = max(1, round(self.sample_rate * WINDOW_SECONDS))
        self.hop = max(1, round(self.sample_rate * HOP_SECONDS))
        self.min_segment = round(self.sample_rate * min_segment)
        self.max_segment = round(self.sample_rate * max_segment)
        self.lookback = round(self.sample_rate * lookback)
        self.pause_frames = max(1, round(pause / HOP_SECONDS))
        self.audio = _empty()
        self.origin = 0      # self.audio[0] 是整段錄音的第幾個取樣
        self.total = 0       # 已經收到的取樣數
        self.levels = []     # 每個窗的 dBFS
        self.quiet = []
        self.next_frame = 0
        self.start = 0       # 目前這段從第幾個取樣開始
        self.run = 0         # 連續安靜的窗數
        self.threshold = None

    def _threshold(self):
        import numpy as np
        levels = np.asarray(self.levels)
        low, high = np.percentile(levels, 10), np.percentile(levels, 90)
        return float(low + 0.5 * (high - low))

    def _slice(self, begin, end):
        return self.audio[begin - self.origin:end - self.origin].copy()

    def _cut(self, at, reason):
        segment = {"audio": self._slice(self.start, at), "start": self.start / self.sample_rate,
                   "end": at / self.sample_rate, "reason": reason}
        self.start = at
        return segment

    def feed(self, samples):
        import numpy as np
        segments = []
        if len(samples):
            self.audio = np.concatenate([self.audio, np.asarray(samples, dtype=np.float32)])
            self.total += len(samples)
        first = self.next_frame
        while self.next_frame * self.hop + self.window <= self.total:
            begin = self.next_frame * self.hop
            self.levels.append(_dbfs(self._slice(begin, begin + self.window)))
            self.next_frame += 1
        if self.next_frame == first:
            return segments
        self.threshold = self._threshold()
        for index in range(first, self.next_frame):
            quiet = self.levels[index] < self.threshold or self.levels[index] < SILENCE_RMS_DBFS
            self.quiet.append(quiet)
            self.run = self.run + 1 if quiet else 0
            heard = index * self.hop + self.window  # 這個窗整個聽完的時間點
            if heard - self.start >= self.max_segment:
                # 硬切：最後 5 秒裡最安靜的窗；同樣安靜時取比較後面的，段落多留一點。
                candidates, j = [], index
                while j >= 0 and j * self.hop + self.window // 2 > max(heard - self.lookback, self.start):
                    candidates.append(j)
                    j -= 1
                best = min(candidates, key=lambda j: (self.levels[j], -j))
                at = best * self.hop + self.window // 2
                segments.append(self._cut(at, "hard"))
                self.run = 0
                for j in range(index, best, -1):
                    if j * self.hop < at or not self.quiet[j]:
                        break
                    self.run += 1
            elif heard - self.start >= self.min_segment and self.run >= self.pause_frames:
                segments.append(self._cut(heard, "pause"))
                self.run = 0
        keep = min(self.start, self.next_frame * self.hop)
        if keep > self.origin:
            self.audio = self.audio[keep - self.origin:]
            self.origin = keep
        return segments

    def flush(self):
        """錄音結束：剩下還沒切的那一段。"""
        segment = {"audio": self._slice(self.start, self.total), "start": self.start / self.sample_rate,
                   "end": self.total / self.sample_rate, "reason": "tail"}
        self.start = self.total
        return segment


def to_asr_rate(audio, sample_rate):
    import numpy as np
    if sample_rate == ASR_SAMPLE_RATE or not len(audio):
        return np.asarray(audio, dtype=np.float32)
    from scipy.signal import resample_poly
    divisor = math.gcd(int(sample_rate), ASR_SAMPLE_RATE)
    return resample_poly(audio, ASR_SAMPLE_RATE // divisor, int(sample_rate) // divisor).astype(np.float32)


def join_texts(parts):
    """把各段文字接起來：中文直接相連，英文或數字相鄰時補一個空格。"""
    out = ""
    for part in parts:
        part = (part or "").strip()
        if not part:
            continue
        if out and out[-1].isascii() and out[-1].isalnum() and part[0].isascii() and part[0].isalnum():
            out += " "
        out += part
    return out


class StreamSession:
    """一次口述的串流狀態。

    recognize(audio_16k, context, quiet, final) -> {"text", "segments", "notes"}
      context 是前面已辨識文字的結尾，接在辨識提示後面；final 為真時不要退到高溫度重試。
    post(text) -> dict 或 None：每段辨識完立刻做的整理（一般整理或整理版改寫）；None 代表不做。
    """

    def __init__(self, audio_path, mode, recognize, post=None, source_id=None, clock=None):
        import time
        self.audio_path = str(audio_path)
        self.mode = mode
        self.source_id = source_id
        self.recognize = recognize
        self.post = post
        self.clock = clock or time.monotonic
        self.wav = GrowingWav(audio_path)
        self.segmenter = None
        self.chunks = []
        self.timings = {"recognize": 0.0, "post": 0.0}
        self.finished = False
        self.last_audio = None  # (段的 index, 原取樣率音訊)：只留最後一段，給太短的結尾段接回去

    def disable_post(self):
        self.post = None

    @property
    def texts(self):
        return [chunk["text"] for chunk in self.chunks if chunk["text"]]

    def _new_chunk(self, segment):
        chunk = {"index": len(self.chunks), "start": segment["start"], "end": segment["end"],
                 "reason": segment["reason"], "text": "", "segments": [], "notes": [],
                 "skipped": None, "post": None}
        self.chunks.append(chunk)
        return chunk

    def _recognize_into(self, chunk, audio, energy, context, final):
        """辨識 audio（16 kHz），結果寫進 chunk；有整理就接著整理。"""
        started = self.clock()
        heard = self.recognize(audio, context=context, quiet=energy["quiet"], final=final)
        self.timings["recognize"] += self.clock() - started
        chunk["text"] = (heard.get("text") or "").strip()
        chunk["notes"] = list(heard.get("notes") or [])
        chunk["segments"] = [{**row, "start": row["start"] + chunk["start"], "end": row["end"] + chunk["start"]}
                             for row in heard.get("segments") or []
                             if isinstance(row, dict) and isinstance(row.get("start"), (int, float))
                             and isinstance(row.get("end"), (int, float))]
        chunk["asr_seconds"] = round(self.clock() - started, 3)
        dropped = [note for note in chunk["notes"] if str(note).startswith("dropped_")]
        if dropped:
            # 有聲音、卻被品質門檻或腦補防護拿掉：可能是真的說了話只是信心低。串流不能讓這段悄悄消失，
            # 交給整段辨識（有完整的重試階梯）。過不了能量閘的安靜段不會走到這裡。
            raise StreamError(f"有一段辨識被丟掉（{dropped[0]}），改用整段辨識")
        chunk["post"] = None
        if chunk["text"] and self.post is not None:
            started = self.clock()
            chunk["post"] = self.post(chunk["text"])
            self.timings["post"] += self.clock() - started

    def _process(self, segment, final=False):
        audio = to_asr_rate(segment["audio"], self.wav.sample_rate)
        chunk = self._new_chunk(segment)
        if not len(audio):
            chunk["skipped"] = "empty"
            return chunk
        energy = speech_energy(audio)
        if energy["silent"]:
            chunk["skipped"] = "silent"
            return chunk
        context = "".join(self.texts)[-PROMPT_CONTEXT_CHARS:]
        self._recognize_into(chunk, audio, energy, context, final)
        self.last_audio = (chunk["index"], segment["audio"])
        return chunk

    def _process_tail(self, tail):
        """結尾段：沒聲音才跳過；有聲音但太短，就跟前一段接起來重新辨識，取代前一段。"""
        audio = to_asr_rate(tail["audio"], self.wav.sample_rate)
        previous = self.chunks[-1] if self.chunks else None
        mergeable = (previous is not None and previous["text"] and self.last_audio is not None
                     and self.last_audio[0] == previous["index"])
        if not len(audio) or speech_energy(audio)["silent"] or tail["end"] - tail["start"] >= MIN_TAIL_SECONDS or not mergeable:
            return self._process(tail, final=True), False
        import numpy as np
        native = np.concatenate([self.last_audio[1], tail["audio"]])
        merged = to_asr_rate(native, self.wav.sample_rate)
        energy = speech_energy(merged)
        context = "".join(chunk["text"] for chunk in self.chunks[:-1] if chunk["text"])[-PROMPT_CONTEXT_CHARS:]
        kept = {key: previous[key] for key in ("text", "segments", "notes", "post", "end")}
        previous["end"] = tail["end"]
        self._recognize_into(previous, merged, energy, context, final=False)
        if not previous["text"]:
            # 接起來反而什麼都沒認出來：保留前一段原本的結果，不讓已經聽到的話消失。
            previous.update(kept)
            chunk = self._new_chunk(tail)
            chunk["skipped"] = "merge_empty"
            return chunk, False
        previous["merged_tail"] = True
        self.last_audio = (previous["index"], native)
        return previous, True

    def _drain(self, final=False):
        samples = self.wav.read_new(final=final)
        if self.segmenter is None:
            if self.wav.sample_rate is None:
                return []
            self.segmenter = Segmenter(self.wav.sample_rate)
        return [self._process(segment) for segment in self.segmenter.feed(samples)]

    def step(self):
        if self.finished:
            raise StreamError("這次口述已經結束")
        done = self._drain()
        return self.status(len(done))

    def status(self, new_chunks=0):
        return {"streaming": True, "chunks": len(self.texts), "segments": len(self.chunks),
                "new_segments": new_chunks, "busy": False, "received_seconds": self.received_seconds(),
                "pending_seconds": self.pending_seconds(), "post": self.post is not None}

    def received_seconds(self):
        return round(self.segmenter.total / self.segmenter.sample_rate, 2) if self.segmenter else 0.0

    def pending_seconds(self):
        if not self.segmenter:
            return 0.0
        return round((self.segmenter.total - self.segmenter.start) / self.segmenter.sample_rate, 2)

    def finish(self):
        """讀完剩下的音訊、辨識最後一段。結尾段太短或沒聲音就跳過。"""
        if self.finished:
            raise StreamError("這次口述已經結束")
        started = self.clock()
        self._drain(final=True)
        if self.segmenter is None:
            raise StreamError("錄音檔沒有可讀的音訊")
        before = dict(self.timings)
        tail = self.segmenter.flush()
        tail_chunk, merged = self._process_tail(tail)
        self.finished = True
        return {
            "text": join_texts(self.texts),
            "tail_seconds": round(tail["end"] - tail["start"], 3),
            "tail_skipped": None if merged else tail_chunk["skipped"],
            "tail_merged": merged,
            "tail_recognize_seconds": round(self.timings["recognize"] - before["recognize"], 3),
            "tail_post_seconds": round(self.timings["post"] - before["post"], 3),
            "finish_seconds": round(self.clock() - started, 3),
            "duration_seconds": round(self.segmenter.total / self.segmenter.sample_rate, 3),
            "hard_cuts": sum(1 for chunk in self.chunks if chunk["reason"] == "hard"),
        }
