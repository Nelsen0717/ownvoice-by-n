"""會議錄音的會後處理：長錄音切塊辨識、可續跑，再用本機小模型整理重點。

整條流程不連網、不用付費服務。辨識與整理都是「函式注入」：
  recognize(audio_float32) -> {"segments": [{"start","end","text",...}]}（時間相對這一塊）
  generate(system, user, max_tokens) -> str
測試用假函式；真的執行由 LocalModels 提供（沿用 server.py 的 Engine 載入模型、字庫提示與防護）。

資料夾裡留下：transcript.json、逐字稿.md、重點.md、會議記錄.md、process.json；
工作檔在 chunks/（每塊辨識結果）與 summary/（每塊整理結果），重跑會跳過已完成的。
"""
import contextlib
import difflib
import hashlib
import json
import math
import os
import re
import shutil
import resource
import time
from datetime import datetime
from pathlib import Path

import meeting_speakers
import action_rules
import name_guess

SR = 16000
HOP_S = 0.1
CHUNK_MAX_S = 28.0   # 每小段當一段短錄音送辨識，才每段都吃到字庫提示與標點風格
SEARCH_WINDOW_S = None  # 預設取 max_s 的 20%
OVERLAP_S = 1.0
TAIL_TOLERANCE_S = 1.5
BLOCK_CHARS = 1000
GROUP_POINTS = 18
PROMPT_VERSION = "v4"   # v4（2026-11-23）：待辦的提示講清楚什麼不算待辦、不寫「你」；篩選改成看有沒有照原文寫、擋「當場說話」
CITE_VERSION = "cite-v2"  # 有說話人的塊多一步問行號；標示跟著分人結果變，快取另外算
SILENT_DBFS = -48.0
FALLBACK_NOTE = "這場的重點整理沒有完成，逐字稿在下面"

CJK = r"㐀-鿿"
SENT_END = re.compile(r"[。！？!?；]|\.(?=\s|$)")


def now():
    return time.monotonic()


def peak_rss_mb():
    return round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024 / 1024, 1)


def atomic_write(path, text):
    atomic_write_bytes(path, text.replace("賬", "帳").encode("utf-8"))


# 重新辨識（--redo-asr）的寫檔紀錄：(場次資料夾, 紀錄檔)。設了的時候，寫進這一場最上層的每個檔，寫之前先記下「哪個檔、寫成什麼（sha256）」，
# 做不成或行程被砍之後放回備份時，才分得出「這一輪自己寫的」與「別的路（例如畫面直接寫 session.json）改的」。見 meeting_process.RedoAsr。
WRITE_JOURNAL = None


def _journal(path, raw):
    if WRITE_JOURNAL is None:
        return
    folder, journal = WRITE_JOURNAL
    if Path(path).parent != folder:
        return
    import hashlib
    fd = os.open(journal, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, f"{Path(path).name}\t{hashlib.sha256(raw).hexdigest()}\n".encode("utf-8"))
        os.fsync(fd)
    finally:
        os.close(fd)


def atomic_write_bytes(path, raw):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    _journal(path, raw)
    # 暫存檔名帶行程編號：萬一兩個行程同時寫同一場，不會互相覆蓋對方寫到一半的暫存檔。
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    try:
        tmp.write_bytes(raw)
        os.replace(tmp, path)
    except OSError:
        tmp.unlink(missing_ok=True)   # 寫不進去（唯讀、目標是資料夾）：不留半個暫存檔
        raise


def write_json(path, data):
    atomic_write(path, json.dumps(data, ensure_ascii=False, indent=1))


def read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def clock(seconds):
    seconds = max(0, int(seconds))
    return f"{seconds // 3600:02d}:{seconds % 3600 // 60:02d}:{seconds % 60:02d}"


# ---------------------------------------------------------------- 讀 WAV

class WavSource:
    """寬容的 WAV 讀取：標頭長度不對（錄到一半當掉）就用檔案大小；不是 16 kHz 單聲道 16-bit 就整檔讀進來轉。"""

    def __init__(self, path):
        import numpy as np
        self.path = Path(path)
        self._mem = None
        self._map = None
        self.frames = 0
        size = self.path.stat().st_size
        fmt = None
        data_off = data_len = None
        with open(self.path, "rb") as f:
            head = f.read(12)
            if len(head) == 12 and head[:4] == b"RIFF":
                pos = 12
                while pos + 8 <= size:
                    f.seek(pos)
                    cid, clen = f.read(4), int.from_bytes(f.read(4), "little")
                    if cid == b"fmt ":
                        raw = f.read(min(clen, 40))
                        fmt = (int.from_bytes(raw[0:2], "little"), int.from_bytes(raw[2:4], "little"),
                               int.from_bytes(raw[4:8], "little"), int.from_bytes(raw[14:16], "little"))
                    elif cid == b"data":
                        data_off = pos + 8
                        avail = size - data_off
                        data_len = avail if clen in (0, 0xFFFFFFFF) or clen > avail else clen
                        break
                    pos += 8 + clen + (clen & 1)
        simple = fmt is not None and data_off is not None and fmt[0] in (1, 0xFFFE) and fmt[1] == 1 and fmt[2] == SR and fmt[3] == 16
        if simple:
            n = data_len // 2
            self.frames = n
            if n:
                self._map = np.memmap(self.path, dtype="<i2", mode="r", offset=data_off, shape=(n,))
        else:
            import soundfile as sf
            from scipy.signal import resample_poly
            audio, rate = sf.read(str(self.path), dtype="float32", always_2d=True)
            audio = audio.mean(axis=1)
            if rate != SR:
                g = math.gcd(int(rate), SR)
                audio = resample_poly(audio, SR // g, int(rate) // g).astype("float32")
            self._mem = audio
            self.frames = len(audio)

    @property
    def seconds(self):
        return self.frames / SR

    def read(self, start_s, end_s):
        import numpy as np
        a = max(0, int(round(start_s * SR)))
        b = min(self.frames, int(round(end_s * SR)))
        if b <= a:
            return np.zeros(0, dtype="float32")
        if self._mem is not None:
            return np.array(self._mem[a:b], dtype="float32")
        return np.asarray(self._map[a:b], dtype="float32") / 32768.0


def energy_power(source, hop_s=HOP_S):
    """每 0.1 秒一格的平均功率（線性）。串流讀，不把整場載進記憶體。"""
    import numpy as np
    hop = int(round(SR * hop_s))
    total = int(math.ceil(source.frames / hop))
    out = np.zeros(total, dtype="float64")
    block = hop * 600
    for start in range(0, source.frames, block):
        x = source.read(start / SR, (start + block) / SR).astype("float64")
        pad = (-len(x)) % hop
        if pad:
            x = np.concatenate([x, np.zeros(pad)])
        out[start // hop:start // hop + len(x) // hop] = (x.reshape(-1, hop) ** 2).mean(axis=1)
    return out


def to_db(power):
    import numpy as np
    return 10 * np.log10(np.maximum(power, 1e-12))


# ---------------------------------------------------------------- 切塊

FLAT_DB = 6.0


def plan_chunks(power, total_s, max_s=CHUNK_MAX_S, window_s=SEARCH_WINDOW_S, overlap_s=OVERLAP_S):
    """回傳切塊計畫。切點一律選在允許範圍（約 max_s 的後 45%，28 秒時是第 15 到 28 秒）內能量最低的 0.2 秒，
    不要求「夠安靜」，也不重疊；只有那個範圍的能量平坦（高低差不到 6 dB，找不到低點）才硬切在 max_s 並前後重疊 1 秒。"""
    import numpy as np
    chunks = []
    if total_s <= 0.05:
        return chunks
    window_s = window_s if window_s else max_s * 0.45
    p2 = np.convolve(power, np.ones(2) / 2, mode="valid") if len(power) >= 2 else power
    db2 = to_db(p2)
    pos, overlap = 0.0, 0.0
    while pos < total_s - 0.05:
        start = max(0.0, pos - overlap)
        if total_s - pos <= max_s + TAIL_TOLERANCE_S:
            end, cut, next_overlap = total_s, "end", 0.0
        else:
            lo_s = pos + max_s - window_s
            hi_s = pos + max_s
            i0, i1 = int(lo_s / HOP_S), min(len(db2) - 1, int(hi_s / HOP_S) - 2)
            if i1 < i0 or not len(db2):
                end, cut, next_overlap = hi_s, "hard", overlap_s
            else:
                seg = db2[i0:i1 + 1]
                idx = i0 + int(np.argmin(seg))
                if float(seg.max() - seg.min()) < FLAT_DB:
                    end, cut, next_overlap = hi_s, "hard", overlap_s
                else:
                    end, cut, next_overlap = (idx + 1.0) * HOP_S, "quiet", 0.0
        chunks.append({"index": len(chunks), "start": round(start, 3), "end": round(end, 3),
                       "overlap_before": round(pos - start, 3), "cut": cut})
        pos, overlap = end, next_overlap
    return chunks


# ---------------------------------------------------------------- 文字小工具

def compact(text):
    return re.sub(r"[\s，。、！？!?,.・·…—－:：;；\-「」『』()（）\"']", "", text or "")


HALF_TO_FULL = {",": "，", "?": "？", "!": "！", ";": "；", ":": "："}
END_MARK = re.compile(r"[，。、！？；：!?,.;:…」』）)]$")


SPACE_AS_COMMA = re.compile(f"(?<=[{CJK}%])[ \t\u3000]+(?=[{CJK}])")


def normalize_punctuation(text):
    """辨識器常給半形標點；夾在中文旁邊的換成全形（數字裡的小數點、英文網址不動）。
    有些小段用空白代替標點：中文字（或 %）與中文字之間的空白換成逗號；英文單字、數字與單位旁的空白保留。"""
    text = SPACE_AS_COMMA.sub("，", text)
    out = []
    for i, ch in enumerate(text):
        prev = text[i - 1] if i else ""
        nxt = text[i + 1] if i + 1 < len(text) else ""
        near_cjk = bool(re.match(f"[{CJK}]", prev)) or bool(re.match(f"[{CJK}]", nxt))
        if ch in HALF_TO_FULL and near_cjk:
            out.append(HALF_TO_FULL[ch])
        elif ch == "." and (re.match(f"[{CJK}]", prev) or re.match(f"[{CJK}]", nxt)) and not nxt.isdigit():
            out.append("。")
        else:
            out.append(ch)
    return "".join(out)


def join_text(parts):
    """片段接成一段。parts 的元素是文字，或 (文字, 與上一片段的停頓秒數)。
    前一片段結尾沒有標點時才補：停頓夠久補句號，否則補逗號（多半是被切在句子中間）。"""
    out = ""
    for part in parts:
        gap = 0.0
        if isinstance(part, tuple):
            part, gap = part
        part = (part or "").strip()
        if not part:
            continue
        if out and re.search(r"[A-Za-z0-9]$", out) and re.match(r"[A-Za-z0-9]", part):
            out += " "
        elif out and not END_MARK.search(out) and re.match(f"[{CJK}A-Za-z0-9]", part):
            out += "。" if gap >= 0.8 else "，"
        out += part
    if out and re.search(f"[{CJK}A-Za-z0-9]$", out):
        out += "。"
    return out


def trim_text_overlap(prev, new, min_len=3, max_len=24):
    """上一段結尾跟這一段開頭重複的字，從這一段拿掉。"""
    a, b = prev.rstrip(), new.lstrip()
    for k in range(min(max_len, len(a), len(b)), min_len - 1, -1):
        if a[-k:] == b[:k]:
            return b[k:].lstrip("，、 ")
    return new


def merge_chunks(chunks):
    """把一條聲音的各塊結果接成一串片段；重疊的地方在重疊區正中間分界，再去掉重複的字。"""
    out = []
    for chunk in sorted(chunks, key=lambda c: c["index"]):
        overlap = float(chunk.get("overlap_before") or 0)
        boundary = chunk["start"] + overlap / 2
        segs = [dict(s, chunk=chunk["index"]) for s in chunk.get("segments", [])]
        if overlap > 0:
            out = [s for s in out if (s["start"] + s["end"]) / 2 < boundary or s.get("failed")]
            segs = [s for s in segs if (s["start"] + s["end"]) / 2 >= boundary]
        for seg in segs:
            if out and segs and seg is segs[0] and not seg.get("failed") and not out[-1].get("failed") and out[-1].get("chunk") != seg["chunk"]:
                cut_text = drop_stub_sentence(out[-1]["text"], seg["text"])
                if cut_text != out[-1]["text"]:
                    if compact(cut_text):
                        out[-1] = dict(out[-1], text=cut_text)
                    else:
                        out.pop()
            if out and not seg.get("failed") and not out[-1].get("failed"):
                if compact(seg["text"]) == compact(out[-1]["text"]) and len(compact(seg["text"])) >= 4:
                    continue
                if overlap > 0 and seg is segs[0]:
                    trimmed = trim_text_overlap(out[-1]["text"], seg["text"])
                    if not compact(trimmed):
                        continue
                    seg = dict(seg, text=trimmed)
            out.append(seg)
    return out


REPEAT_RUN = re.compile(r"(.{1,6}?)\1{5,}", re.S)


def has_repeat(text):
    """同一個字或 2 到 6 字的片段連續出現 6 次以上（辨識器卡住的亂碼）。"""
    return bool(REPEAT_RUN.search(text or ""))


def collapse_repeats(text):
    """連續重複的部分只留第一次。回傳 (新文字, 被截掉的片段清單)。"""
    found = []

    def keep_first(m):
        found.append({"unit": m.group(1), "times": len(m.group(0)) // max(1, len(m.group(1)))})
        return m.group(1)
    return REPEAT_RUN.sub(keep_first, text or ""), found


def drop_stub_sentence(prev_text, next_text):
    """前一段結尾若是被硬補成一句的殘句（很短、且下一段開頭幾個字又出現在裡面），把那句拿掉。"""
    body = prev_text.rstrip()
    trimmed = body.rstrip("。！？!?，、；")
    parts = re.split(r"(?<=[。！？!?；])", trimmed)
    last = parts[-1] if parts else ""
    head = compact(next_text)[:4]
    if len(compact(last)) < 3 or len(compact(last)) > 14 or len(head) < 3 or head not in compact(last):
        return prev_text
    return "".join(parts[:-1])


def sentence_count(text):
    return max(1, len(SENT_END.findall(text)))


def build_paragraphs(segments, gap_s=1.5, max_chars=250, hard_chars=320):
    """同一條聲音的片段依停頓與長度併成段：停頓超過約 1.5 秒（且已有一定長度）、或累積約 250 字換段。"""
    paragraphs, cur = [], None

    def size():
        return sum(len(p[0]) for p in cur["parts"])

    def close():
        nonlocal cur
        if cur:
            cur["text"] = join_text(cur.pop("parts"))
            paragraphs.append(cur)
            cur = None

    for seg in sorted(segments, key=lambda s: (s["start"], s["end"])):
        if seg.get("failed"):
            close()
            paragraphs.append({"start": seg["start"], "end": seg["end"], "source": seg["source"], "text": seg["text"],
                               "sentences": 0, "failed": True})
            continue
        gap = 0.0
        if cur:
            gap = max(0.0, seg["start"] - cur["end"])
            n = size()
            ends = bool(re.search(r"[。！？!?]$", cur["parts"][-1][0]))
            if (seg["source"] != cur["source"] or seg.get("speaker") != cur.get("speaker") or gap >= 10 or (gap >= gap_s and n >= 40)
                    or (n >= max_chars and (gap >= 0.3 or ends)) or n >= hard_chars):
                close()
        if not cur:
            cur = {"start": seg["start"], "end": seg["end"], "source": seg["source"], "parts": [], "sentences": 0}
            if seg.get("speaker"):
                cur["speaker"] = seg["speaker"]
            gap = 0.0
        cur["parts"].append((seg["text"], gap))
        cur["end"] = max(cur["end"], seg["end"])
        cur["sentences"] += sentence_count(seg["text"])
    close()
    return paragraphs


# ---------------------------------------------------------------- 找錄音檔、時間對齊

PART_STEM = re.compile(r"^(?P<name>[A-Za-z][A-Za-z_-]*)(?:\.(?P<n>\d{1,3}))?$")
MAX_RESUME_GAP_S = 2 * 3600   # 接著錄的兩段中間最多補這麼多靜音（原聲只在當掉後 30 分鐘內問要不要接著錄）


def find_tracks(folder):
    """每條聲音一筆。當掉後接著錄的會有 mic.1.wav、mic.2.wav…（各自的 .timeline.jsonl），收在同一條的 parts 裡。"""
    folder = Path(folder)
    groups = {}
    for wav in sorted(folder.glob("*.wav")):
        if wav.name.startswith((".", "_")):
            continue
        m = PART_STEM.match(wav.stem)
        name, n = (m.group("name"), int(m.group("n") or 0)) if m else (wav.stem, 0)
        timeline = wav.with_suffix(".timeline.jsonl")
        groups.setdefault(name, []).append({"n": n, "wav": wav, "timeline": timeline if timeline.is_file() else None})
    tracks = []
    for name in sorted(groups):
        parts = sorted(groups[name], key=lambda x: x["n"])
        tracks.append({"name": name, "wav": parts[0]["wav"], "timeline": parts[0]["timeline"], "parts": parts})
    return tracks


TIMELINE_SUFFIX = ".timeline.jsonl"
CHUNK_NAME = re.compile(r"^(?P<name>[A-Za-z][A-Za-z_-]*)-(?P<i>\d{4})\.json$")


def removed_tracks(folder, present=None):
    """錄音檔已經不在（自動清掉或手動刪掉）、但這一場整理過的聲音（0.9.17）：每條一筆
    {"name", "wav": None, "timeline": 第一段的時間軸或 None, "parts": [], "audio_removed": True}。
    「整理過」＝ chunks/ 有這一條的辨識暫存，或上一輪的 transcript.json 有這一條。只有時間軸、沒整理過的不算（照以前的做法）。
    present：現在還有錄音檔的聲音名稱（不給就自己找）。"""
    folder = Path(folder)
    present = {t["name"] for t in find_tracks(folder)} if present is None else set(present)
    names = set()
    chunks = folder / "chunks"
    if chunks.is_dir() and not chunks.is_symlink():
        for p in chunks.glob("*.json"):
            m = CHUNK_NAME.match(p.name)
            if m:
                names.add(m.group("name"))
    transcript = read_json(folder / "transcript.json")
    if isinstance(transcript, dict) and isinstance(transcript.get("tracks"), dict):
        names.update(n for n in transcript["tracks"] if isinstance(n, str) and PART_STEM.match(n) and "." not in n)
    out = []
    for name in sorted(names - present):
        timelines = []
        for tl in folder.glob(f"{name}*{TIMELINE_SUFFIX}"):
            m = PART_STEM.match(tl.name[:-len(TIMELINE_SUFFIX)])
            if m and m.group("name") == name and tl.is_file():
                timelines.append((int(m.group("n") or 0), tl))
        out.append({"name": name, "wav": None, "timeline": min(timelines)[1] if timelines else None, "parts": [],
                    "audio_removed": True})
    return out


def removed_track_rows(folder, name, offset):
    """錄音清掉的那一條：照辨識暫存（chunks/）把已經聽出來的句子拿回來，跟有錄音時重用暫存一模一樣。
    回傳 (各塊結果, 這一條的秒數, 從哪裡拿的)；暫存一塊都沒有就退回上一輪 transcript.json 裡這一條的句子。"""
    folder = Path(folder)
    rows = []
    for p in sorted((folder / "chunks").glob(f"{name}-*.json")):
        m = CHUNK_NAME.match(p.name)
        data = read_json(p) if m and m.group("name") == name else None
        if isinstance(data, dict) and data.get("version") == 1 and isinstance(data.get("segments"), list) \
                and isinstance(data.get("index"), int) and _num(data.get("start")) and _num(data.get("end")):
            rows.append(data)
    if rows:
        return rows, max(float(r["end"]) for r in rows), "chunks"
    transcript = read_json(folder / "transcript.json")
    transcript = transcript if isinstance(transcript, dict) else {}
    segs = [s for s in transcript.get("segments") or []
            if isinstance(s, dict) and s.get("source") == name and not s.get("failed") and _num(s.get("start")) and _num(s.get("end"))]
    old = transcript["tracks"].get(name) if isinstance(transcript.get("tracks"), dict) else None
    old = old.get("offset") if isinstance(old, dict) else None
    old = float(old) if _num(old) else offset
    keep = {"start", "end", "text", "no_speech_prob", "avg_logprob"}
    back = [{**{k: v for k, v in s.items() if k in keep}, "text": s.get("heard") or s.get("text") or "",
             "start": round(float(s["start"]) - old, 2), "end": round(float(s["end"]) - old, 2)} for s in segs]
    end = max([s["end"] for s in back] or [0.0])
    return [{"version": 1, "track": name, "index": 0, "start": 0.0, "end": end, "overlap_before": 0.0, "cut": "end",
             "segments": back, "mode": "prompt"}] if back else [], end, "transcript"


def timeline_anchors(path):
    """時間軸裡有 frame 與 wall（牆上時鐘，秒）的列。"""
    rows = []
    if not path:
        return rows
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                try:
                    row = json.loads(line)
                    rows.append((int(row["frame"]), float(row["wall"])))
                except (ValueError, KeyError, TypeError):
                    continue
    except OSError:
        pass
    return rows


def part_wall_span(part, frames):
    """這一段第 0 個樣本與最後一個樣本的牆上時間；讀不到回 (None, None)。
    跨重開機、跨睡眠都只能靠牆上時鐘（系統時鐘重開機會歸零、睡眠時不走）。"""
    rows = timeline_anchors(part["timeline"])
    if not rows:
        return None, None
    f0, w0 = rows[0]
    fl, wl = rows[-1]
    return w0 - f0 / SR, wl + (frames - fl) / SR


def join_parts(folder, track, progress=print):
    """接著錄的幾段拼成一條（缺口補靜音），寫到 joined/<名稱>.wav；原始檔不動。只有一段就直接用原檔。
    回傳 (wav 路徑, 缺口清單)。每個缺口：at＝拼好那條的第幾秒開始、seconds＝牆上時鐘量到的實際中斷秒數（讀不到是 None）、
    filled＝實際補了幾秒靜音（最多 MAX_RESUME_GAP_S；超過的部分由 hidden_seconds 在時間戳上補回去）、
    bad＝這個缺口裡讀不出來的錄音檔（0 位元組、壞檔、只有檔頭）。
    中間某一段壞掉不會讓後面好的段一起不見：壞的那段當缺口，前後照牆上時間接起來。"""
    import numpy as np
    parts = track["parts"]
    if len(parts) <= 1:
        return track["wav"], []
    folder = Path(folder)
    good, bad_before = [], {}
    pending_bad, lead_wall = [], None
    for part in parts:
        try:
            src = WavSource(part["wav"])
            if src.frames <= 0:
                raise ValueError("沒有聲音資料")
        except Exception as exc:
            progress(f"[{track['name']}] {part['wav'].name} 讀不出來，當成缺口：{type(exc).__name__}")
            pending_bad.append(part["wav"].name)
            if not good and lead_wall is None:
                lead_wall = part_wall_span(part, 0)[0]
            continue
        if pending_bad:
            bad_before[len(good)] = pending_bad
            pending_bad = []
        good.append((part, src))
    if not good:
        raise ValueError("每一段都讀不出來")
    placed, gaps, pos, prev_end = [], [], 0, None
    for k, (part, src) in enumerate(good):
        start_wall, end_wall = part_wall_span(part, src.frames)
        bad = bad_before.get(k)
        if k == 0 and bad:
            # 第一段就壞了：從它的開始時間補到第一個好的段，時間位移（offset）仍以第一段的時間軸為準
            actual = None if lead_wall is None or start_wall is None else max(0.0, start_wall - lead_wall)
            if actual is None:
                track["timeline"] = part["timeline"]   # 對不上就改用第一個好的段的時間軸算位移
            filled = min(MAX_RESUME_GAP_S, actual or 0.0)
            gaps.append(gap_entry(0.0, actual, filled, bad))
            pos += int(round(filled * SR))
        elif placed:
            actual = None if start_wall is None or prev_end is None else max(0.0, start_wall - prev_end)
            filled = min(MAX_RESUME_GAP_S, actual or 0.0)
            gaps.append(gap_entry(pos / SR, actual, filled, bad))
            pos += int(round(filled * SR))
        placed.append((pos, src))
        pos += src.frames
        prev_end = end_wall
    if pending_bad:   # 最後幾段壞掉：後面沒有東西要接，只記下來
        gaps.append({**gap_entry(pos / SR, None, 0.0, pending_bad), "trailing": True})
    out_dir = folder / "joined"
    out_dir.mkdir(exist_ok=True)
    out = out_dir / f"{track['name']}.wav"
    signature = [[p["wav"].name, p["wav"].stat().st_size, p["timeline"].stat().st_size if p["timeline"] else 0] for p in parts]
    manifest = out_dir / f"{track['name']}.json"
    old = read_json(manifest, {}) or {}
    if out.is_file() and old.get("parts") == signature and old.get("frames") == pos:
        return out, gaps
    tmp = out.with_suffix(".tmp")
    with open(tmp, "wb") as f:
        f.write(b"RIFF" + (36 + pos * 2).to_bytes(4, "little") + b"WAVEfmt " + (16).to_bytes(4, "little")
                + (1).to_bytes(2, "little") + (1).to_bytes(2, "little") + SR.to_bytes(4, "little")
                + (SR * 2).to_bytes(4, "little") + (2).to_bytes(2, "little") + (16).to_bytes(2, "little")
                + b"data" + (pos * 2).to_bytes(4, "little"))
        written = 0
        for start, src in placed:
            if start > written:
                remaining = start - written
                while remaining > 0:
                    n = min(remaining, SR * 60)
                    f.write(b"\0\0" * n)
                    remaining -= n
                written = start
            step = SR * 60
            for a in range(0, src.frames, step):
                audio = src.read(a / SR, min(src.frames, a + step) / SR)
                f.write((np.clip(audio, -1, 1) * 32767).round().astype("<i2").tobytes())
            written += src.frames
    tmp.replace(out)
    write_json(manifest, {"parts": signature, "frames": pos, "gaps": gaps})
    progress(f"[{track['name']}] 接著錄的 {len(parts)} 段拼成一條，補了 {len(gaps)} 個缺口")
    return out, gaps


def gap_entry(at, actual, filled, bad=None):
    """缺口紀錄。filled 只在跟實際秒數不同（超過上限）時才寫。"""
    g = {"at": round(at, 2), "seconds": None if actual is None else round(actual, 1)}
    if actual is not None and round(filled, 1) != g["seconds"]:
        g["filled"] = round(filled, 1)
    if bad:
        g["bad"] = bad
    return g


def hidden_seconds(gaps, t, before=False):
    """拼好那條的第 t 秒之前，因為缺口超過上限而沒補進去的秒數；加回去就是真正的時間。
    before=True 只算開始於 t 之前的缺口（缺口本身那一行用）。"""
    total = 0.0
    for g in gaps or []:
        if g.get("seconds") is None:
            continue
        if g["at"] < t or (not before and g["at"] <= t):
            total += max(0.0, g["seconds"] - g.get("filled", g["seconds"]))
    return total


def timeline_start_ns(path):
    """檔案第 0 個樣本對應的系統時鐘（奈秒）；讀不到回 None。"""
    if not path:
        return None
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                row = json.loads(line)
                return int(row["host_ns"]) - int(row["frame"] / SR * 1e9)
    except (OSError, ValueError, KeyError, TypeError):
        return None
    return None


def track_offsets(tracks):
    starts = {t["name"]: timeline_start_ns(t["timeline"]) for t in tracks}
    known = [v for v in starts.values() if v is not None]
    base = min(known) if known else 0
    out = {}
    for name, ns in starts.items():
        off = (ns - base) / 1e9 if ns is not None else 0.0
        out[name] = off if 0 <= off < 6 * 3600 else 0.0
    return out


# ---------------------------------------------------------------- 辨識

def prompt_echo(text, prompt):
    """片段只是把字庫提示念出來（靜音時常見）。"""
    t, p = compact(text), compact(prompt or "")
    if len(t) < 6 or not p:
        return False
    if t in p:
        return True
    grams = {t[i:i + 4] for i in range(len(t) - 3)}
    return bool(grams) and sum(1 for g in grams if g in p) / len(grams) >= 0.8


def filter_segments(raw_segments, audio, prompt="", quiet=False, guard=None, convert=None, silent_below_db=SILENT_DBFS):
    """辨識出來的片段逐一過防護；回傳 (保留的片段, 被丟掉的紀錄)。時間相對這一塊。"""
    if guard is None:
        from asr_guard import clean_transcript as guard
    from audio_gate import speech_energy
    kept, dropped = [], []
    for seg in raw_segments or []:
        text = (seg.get("text") or "").strip()
        if not text:
            continue
        text = normalize_punctuation(to_traditional(text, convert))
        seg = {**seg, "text": text}
        s, e = float(seg.get("start", 0)), float(seg.get("end", 0))
        why = None
        part = audio[int(max(0, s) * SR):int(max(0, e) * SR)] if audio is not None else None
        if part is not None and len(part) > 0 and speech_energy(part)["rms_max_dbfs"] < silent_below_db:
            why = "silent_span"
        elif prompt_echo(text, prompt):
            why = "prompt_echo"
        else:
            cleaned, notes = guard(text, [seg], quiet=quiet)
            if not cleaned.strip():
                why = ",".join(notes) or "guard"
            else:
                text = cleaned.strip()
        if why:
            dropped.append({"reason": why, "start": round(s, 2), "end": round(e, 2), "text": text[:60]})
            continue
        if kept and compact(kept[-1]["text"]) == compact(text) and len(compact(text)) >= 4:
            dropped.append({"reason": "repeat", "start": round(s, 2), "end": round(e, 2), "text": text[:60]})
            continue
        kept.append({"start": round(s, 2), "end": round(e, 2), "text": text})
    return kept, dropped


TARGET_P95_DB = -18.0
MAX_GAIN_DB = 36.0
MIN_RANGE_DB = 8.0


def noise_floor_db(power):
    """這條錄音自己的底噪：整條 0.1 秒格音量的第 10 百分位。"""
    import numpy as np
    if not len(power):
        return -120.0
    db = to_db(power)
    return float(np.percentile(db, 10))


def normalize_chunk(audio, floor_db):
    """依這場錄音自己的底噪判斷有沒有說話，並把這一塊拉到合理音量再送辨識。

    有沒有聲音看「這塊的高音量（第 95 百分位）比整條錄音的底噪高多少」，不用寫死的絕對值；
    高出不到 8 dB 視為沒人說話（底噪不會被放大成人聲）。放大有上限 36 dB，也不會讓峰值爆掉。
    回傳 (處理後的音訊, 資訊)。"""
    import numpy as np
    hop = int(SR * HOP_S)
    n = len(audio) // hop
    info = {"silent": True, "gain_db": 0.0, "p95_db": -120.0, "floor_db": round(floor_db, 1), "voiced": 0.0}
    if n < 3:
        return audio, info
    power = (audio[:n * hop].astype("float64").reshape(n, hop) ** 2).mean(axis=1)
    db = to_db(power)
    p95 = float(np.percentile(db, 95))
    info["p95_db"] = round(p95, 1)
    info["voiced"] = round(float(np.mean(db > floor_db + MIN_RANGE_DB)), 2)
    if p95 < -85 or p95 - floor_db < MIN_RANGE_DB:
        return audio, info
    peak_db = 20 * math.log10(max(float(np.max(np.abs(audio))), 1e-9))
    gain = max(0.0, min(TARGET_P95_DB - p95, MAX_GAIN_DB, -1.0 - peak_db))
    info.update(silent=False, gain_db=round(gain, 1))
    if gain > 0:
        audio = np.clip(audio * (10 ** (gain / 20)), -1.0, 1.0).astype("float32")
    return audio, info


def chunk_path(workdir, track, index):
    return Path(workdir) / "chunks" / f"{track}-{index:04d}.json"


def load_done_chunk(workdir, track, plan):
    data = read_json(chunk_path(workdir, track, plan["index"]))
    if not data or data.get("version") != 1:
        return None
    if abs(data.get("start", -1) - plan["start"]) > 0.01 or abs(data.get("end", -1) - plan["end"]) > 0.01:
        return None
    if data.get("masked") != plan.get("masked"):
        # 0.9.18：碰到提示音遮罩的塊，鑰匙多一項「遮掉哪幾段」；遮罩不一樣（含 0.9.17 以前沒遮的暫存）就重聽。沒碰到的塊兩邊都沒有這一項
        return None
    return data


MAX_CHARS_PER_SECOND = 9.0


def _accepts_flag(fn):
    import inspect
    try:
        params = inspect.signature(fn).parameters
    except (TypeError, ValueError):
        return False
    return "use_prompt" in params or any(p.kind == p.VAR_KEYWORD for p in params.values())


def judge_result(raw_segments, kept, dropped, seconds, level):
    """這一小段的辨識結果有沒有問題；沒問題回 None。"""
    chars = sum(len(compact(k["text"])) for k in kept)
    if any(has_repeat(k["text"]) for k in kept):
        return "repeat_run"
    if not kept:
        if any(d["reason"] != "silent_span" for d in dropped):
            return "guard_dropped"
        if not raw_segments and level.get("voiced", 0) >= 0.25:
            return "empty_with_speech"
        return None
    if seconds > 0 and chars / seconds > MAX_CHARS_PER_SECOND:
        return "too_many_chars"
    return None


def clamp_to_sound(seg, audio):
    """碰到提示音遮罩的塊（0.9.18）：一句的起點落在遮掉（或本來就是數位靜音）的地方時，往後夾到那一句裡第一個有聲音的樣本，
    「點一句聽原聲」才不會從被遮掉的提示音開始放。時間是這一塊裡的秒數；整句都沒有聲音就不動。"""
    import numpy as np
    a = max(0, int(round(float(seg["start"]) * SR)))
    b = min(len(audio), int(round(float(seg["end"]) * SR)))
    if a >= b or audio[a] != 0:
        return seg
    nz = np.flatnonzero(audio[a:b])
    if not nz.size:
        return seg
    start = (a + int(nz[0])) / SR
    return {**seg, "start": start} if start > float(seg["start"]) else seg


def recognize_track(source, track, plan, recognize, workdir, prompt="", guard=None, progress=print, process=None, convert=None, floor_db=-120.0,
                    reuse=None):
    """辨識一條聲音的所有小段；每段做完就寫檔（一段一個小檔），已完成的跳過。
    帶字庫提示的結果有問題時，同一小段改用不帶提示再辨識一次；兩次都不行才跳過。
    reuse（meeting_asr.LiveReuse）：帶提示的那一次先問會議中解好的結果，鑰匙全對上才用；不帶提示的重試一律自己解。"""
    done, failed = [], []
    flag = _accepts_flag(recognize)

    def call(audio, use_prompt):
        raw, error = None, None
        for _ in (1, 2):
            try:
                raw = recognize(audio, use_prompt=use_prompt) if flag else recognize(audio)
                return raw, None
            except Exception as exc:  # 一段壞掉不拖垮整場；重試一次
                error = f"{type(exc).__name__}: {exc}"
        return None, error

    for item in plan:
        cached = load_done_chunk(workdir, track, item)
        if cached:
            done.append(cached)
            process["chunks"]["cached"] += 1
            continue
        started = now()
        masked = item.get("masked") and hasattr(source, "base")
        # 碰到提示音遮罩的塊（0.9.18）：這一塊有沒有聲音、放大多少，照沒遮的聲音判斷（跟 0.9.17 一樣）；
        # 交給辨識的是遮過的聲音，照同一個放大倍數。遮完一點聲音都不剩就當成沒聲音、不送辨識（整塊 0 送進去模型會腦補）
        raw_audio = source.read(item["start"], item["end"])   # 沒放大的原樣（碰到遮罩的塊是遮過的）；會議中結果重用的鑰匙也照這個
        audio = source.base.read(item["start"], item["end"]) if masked else raw_audio
        seconds = len(audio) / SR
        result = {"version": 1, "track": track, **item, "segments": [], "dropped": [], "skipped": None, "mode": None}
        audio, level = normalize_chunk(audio, floor_db) if len(audio) >= SR * 0.3 else (audio, {"silent": True})
        result["level"] = level
        judge_level = level
        if masked and not level["silent"]:
            import numpy as np
            if not np.any(raw_audio):
                level = {**level, "silent": True}
                result["skipped_why"] = "masked"
            else:
                gain = level.get("gain_db") or 0.0
                audio = np.clip(raw_audio * (10 ** (gain / 20)), -1.0, 1.0).astype("float32") if gain > 0 else raw_audio
                judge_level = {**level, "voiced": normalize_chunk(raw_audio, floor_db)[1]["voiced"]}
        if level["silent"]:
            result["skipped"] = "silent"
            process["chunks"]["silent"] += 1
        else:
            silent_db = max(-60.0, level["floor_db"] + level["gain_db"] + 6.0)
            off = item["start"]
            reused = reuse.lookup(track, item, raw_audio, prompt) if reuse is not None else None

            def run(use_prompt):
                if use_prompt and reused is not None:
                    raw, error = {"segments": reused.get("segments") or []}, None
                else:
                    raw, error = call(audio, use_prompt)
                if raw is None:
                    return None, None, None, error
                kept, dropped = filter_segments(raw.get("segments"), audio, prompt=prompt if use_prompt else "", quiet=False,
                                                guard=guard, convert=convert, silent_below_db=silent_db)
                if masked:
                    kept = [clamp_to_sound(k, raw_audio) for k in kept]
                return raw.get("segments") or [], kept, dropped, None

            raw_s, kept, dropped, error = run(True)
            problem = None if error else judge_result(raw_s, kept, dropped, seconds, judge_level)
            mode = "prompt"
            if error or problem:
                raw2, kept2, dropped2, error2 = run(False)
                problem2 = "error" if error2 else judge_result(raw2, kept2, dropped2, seconds, judge_level)
                result["fallback"] = {"first": error or problem, "second": error2 or problem2}
                if error2 is None and problem2 == "repeat_run":
                    trimmed = []
                    for k in kept2:
                        text, found = collapse_repeats(k["text"])
                        if found:
                            process["repeats"].append({"where": "chunk", "track": track, "index": item["index"], "found": found})
                        trimmed.append({**k, "text": text})
                    kept, dropped, mode = trimmed, dropped2, "no_prompt_trimmed"
                elif error2 is None and problem2 is None:
                    kept, dropped, mode = kept2, dropped2, "no_prompt"
                else:
                    kept, dropped, mode = [], (dropped or []) + (dropped2 or []), "skipped_both"
                    if error and error2:
                        failed.append({"track": track, "index": item["index"], "start": item["start"], "end": item["end"], "error": error2})
                        process["chunks"]["failed"] += 1
                        progress(f"[{track}] 第 {item['index']} 小段辨識失敗：{error2}")
                        continue
            result["mode"] = mode
            result["segments"] = [{**x, "start": round(x["start"] + off, 2), "end": round(x["end"] + off, 2)} for x in kept]
            result["dropped"] = [{**x, "start": round(x["start"] + off, 2), "end": round(x["end"] + off, 2)} for x in dropped]
            process["chunks"]["recognized"] += 1
            process["chunks"]["dropped_segments"] += len(dropped)
        result["asr_seconds"] = round(now() - started, 2)
        write_json(chunk_path(workdir, track, item["index"]), result)
        done.append(result)
        if item["index"] % 10 == 0 or item["index"] == len(plan) - 1:
            progress(f"[{track}] 第 {item['index'] + 1}/{len(plan)} 小段 {clock(item['start'])}")
    return done, failed


# ---------------------------------------------------------------- 重點整理：檢查與解析

CN_DIGIT = {"零": 0, "〇": 0, "一": 1, "二": 2, "兩": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9}
CN_UNIT = {"十": 10, "百": 100, "千": 1000}
CN_RUN = re.compile(r"[零〇一二兩三四五六七八九十百千萬億]+")
NUM_RUN = re.compile(r"\d+(?:[.,]\d+)*")
EN_TOKEN = re.compile(r"[A-Za-z][A-Za-z0-9&.\-]*")


def cn_section(text):
    total, cur = 0, None
    for ch in text:
        if ch in CN_DIGIT:
            cur = CN_DIGIT[ch] if cur is None else cur * 10 + CN_DIGIT[ch]
        elif ch in CN_UNIT:
            total += (cur if cur is not None else 1) * CN_UNIT[ch]
            cur = None
    return total + (cur or 0)


def cn_values(run):
    """中文數字（含 萬、億）換成阿拉伯數字；回傳可能出現的寫法（完整值與各段）。"""
    if not any(ch in "十百千萬億" for ch in run) and len(run) < 2:
        return set()
    values, total = set(), 0
    for part in re.split(r"(?<=億)", run):
        sub = 0
        for piece in re.split(r"(?<=萬)", part):
            unit = 10 ** 4 if piece.endswith("萬") else (10 ** 8 if piece.endswith("億") else 1)
            body = piece.rstrip("萬億")
            v = cn_section(body) if body else (1 if unit > 1 else 0)
            if v:
                values.add(str(v))
            sub += v * unit
        if sub:
            values.add(str(sub))
        total += sub
    if total:
        values.add(str(total))
    # 「二零二六」這種逐字念
    if all(ch in CN_DIGIT for ch in run) and len(run) >= 2:
        values.add("".join(str(CN_DIGIT[ch]) for ch in run))
    return values


def cn_total(run):
    total = 0
    for part in re.split(r"(?<=億)", run):
        sub = 0
        for piece in re.split(r"(?<=萬)", part):
            unit = 10 ** 4 if piece.endswith("萬") else (10 ** 8 if piece.endswith("億") else 1)
            body = piece.rstrip("萬億")
            sub += (cn_section(body) if body else (1 if unit > 1 else 0)) * unit
        total += sub
    return total


def number_forms(text):
    forms = set()
    for m in NUM_RUN.findall(text):
        forms.add(m.replace(",", ""))
    for run in CN_RUN.findall(text):
        # 只算帶單位或至少兩個字的數字詞，避免「一個」「第一」造成雜訊
        if len(run) >= 2 or run in "十百千萬億":
            forms |= cn_values(run)
    return forms


def ungrounded(text, source):
    """回傳這句裡「來源塊沒出現過」的數字與英文名稱；空 list 代表對得上。"""
    problems = []
    src_numbers = number_forms(source)
    for m in NUM_RUN.findall(text):
        value = m.replace(",", "")
        if value not in src_numbers:
            problems.append(m)
    for run in CN_RUN.findall(text):
        if len(run) >= 2 and any(ch in "十百千萬億" for ch in run):
            if str(cn_total(run)) not in src_numbers:
                problems.append(run)
    low = source.casefold()
    for token in EN_TOKEN.findall(text):
        if len(token) >= 2 and token.casefold().strip(".-") not in low:
            problems.append(token)
    return problems


def strip_model_output(raw):
    text = re.sub(r"(?s)<think>.*?</think>", "", raw or "")
    text = re.sub(r"(?s)<think>.*\Z", "", text)
    text = re.sub(r"```[a-zA-Z]*", "", text)
    return text.strip()


def to_traditional(text, convert=None):
    if convert is None:
        from text_rules import traditional as convert
    return convert(text).replace("賬", "帳")


def parse_points(raw, convert=None):
    """回傳 (points, valid)。valid=False 代表格式壞掉（不是清單、沒有任何可用的行）。"""
    text = strip_model_output(raw)
    if not text:
        return [], False
    if re.fullmatch(r"[「『（(]?\s*無\s*[」』）)]?[。.]?", text):
        return [], True
    points = []
    for line in text.splitlines():
        m = re.match(r"^\s*(?:[-*•・]|\d{1,2}[.、)）])\s*(.+?)\s*$", line)
        if not m:
            continue
        point = to_traditional(m.group(1).strip().strip("*").strip(), convert).strip()
        if point and point != "無":
            points.append(point)
    if not points:
        return [], bool(re.search(r"(^|\n)\s*無\s*$", text))
    return points, True


def keep_point(point, source):
    if not 6 <= len(point) <= 120:
        return "length"
    if re.search(r"[぀-ヿЀ-ӿ가-힯]", point):
        return "foreign_script"
    problems = ungrounded(point, source)
    if problems:
        return "ungrounded:" + "|".join(problems[:4])
    return None


def split_blocks(paragraphs, limit=BLOCK_CHARS, label_of=None):
    """逐字稿每約 1000 字一塊；在段落邊界切，單段過長就在句子邊界切。
    有 label_of（段落 → 說話人標示）時，塊裡多一份 lines：每段一行、帶行號與說話人。說話人不給整理模型看，
    模型只回答每一點根據哪幾行，由程式查那幾行是誰說的再掛上（見 attribute_point）。"""
    blocks, cur, size = [], [], 0

    def close():
        nonlocal cur, size
        if cur:
            block = {"index": len(blocks), "start": cur[0]["start"], "end": cur[-1]["end"], "text": "\n".join(p["text"] for p in cur)}
            if label_of:
                block["lines"] = [{"n": i + 1, "speaker": label_of(p), "text": p["text"], "span": [p["start"], p["end"], p.get("source")]}
                                  for i, p in enumerate(cur)]
            blocks.append(block)
        cur, size = [], 0

    for para in paragraphs:
        if para.get("failed"):
            continue
        pieces = [para]
        if len(para["text"]) > limit:
            sentences = re.split(r"(?<=[。！？!?；])", para["text"])
            pieces, acc = [], ""
            for s in sentences:
                if acc and len(acc) + len(s) > limit:
                    pieces.append({**para, "text": acc})
                    acc = ""
                acc += s
            if acc:
                pieces.append({**para, "text": acc})
        for piece in pieces:
            if cur and size + len(piece["text"]) > limit * 1.25:
                close()
            cur.append(piece)
            size += len(piece["text"])
            if size >= limit:
                close()
    close()
    return blocks


BLOCK_SYSTEM = ("你是演講與會議的筆記整理助手。只使用使用者給的那一段逐字稿裡出現的內容，"
                "不補充、不推測、不加入任何沒有出現的資訊。一律使用台灣繁體中文。")


def numbered_text(block):
    """有 lines 的塊：給標人那一步看的逐字稿，每行前面加行號（不含說話人）。"""
    if not block.get("lines"):
        return block["text"]
    return "\n".join(f"［{line['n']}］{line['text']}" for line in block["lines"])


# 一個人講（kind="talk"）的提示用語：整體一律叫「這段內容」，不讓模型自己判斷是演講、課程還是會議（2026-11-25）。
# 改了 talk 的提示就把 TALK_PROMPT_VERSION 往上加（只讓 talk 的重點快取失效，會議的不動）。
TALK_PROMPT_VERSION = "t1"
TALK_BLOCK_LEAD = "以下是一段內容（一個人在講）的逐字稿中的一小段。"
TALK_NAMING = "要提到整體時一律寫「這段內容」，不要寫「這場演講」「這場會議」「這堂課」。"


def block_prompt(text, strict=False, kind=None):
    extra = "只輸出清單，第一個字就是「-」或「無」，不要任何前言或說明。\n" if strict else ""
    if kind == "talk":
        return (TALK_BLOCK_LEAD + "請列出這一段講到的重點，最多 4 點，每點一句話（30 到 60 字），"
                "只能用這一段出現過的內容；數字與英文名稱要照原文寫。每點獨立一行，以「- 」開頭。" + TALK_NAMING +
                "如果這一段沒有實質的重點（例如寒暄、開場、掌聲），只回覆「無」。\n" + extra + "\n【逐字稿】\n" + text)
    return ("以下是一場演講或會議逐字稿中的一小段。請列出這一段講到的重點，最多 4 點，每點一句話（30 到 60 字），"
            "只能用這一段出現過的內容；數字與英文名稱要照原文寫。每點獨立一行，以「- 」開頭。"
            "如果這一段沒有實質的重點（例如寒暄、開場、掌聲），只回覆「無」。\n" + extra + "\n【逐字稿】\n" + text)


ATTR_SYSTEM = "你是會議筆記的校對助手。只回答每條筆記根據逐字稿的哪幾行，不改寫筆記、不加任何說明。"


def attribution_prompt(block, notes):
    """第二步：筆記已經定案，只問每條根據哪幾行。逐字稿只有行號、沒有說話人。"""
    listed = "\n".join(f"{i}. {t}" for i, t in enumerate(notes, 1))
    return ("以下是從一段逐字稿整理出的幾條筆記，和那段逐字稿（每行開頭有行號，例如「［3］」）。"
            "請替每條筆記寫出它根據的逐字稿行號，每條一行，格式為「筆記編號：行號」，例如「1：3」或「2：3,4」；"
            "看不出根據哪一行就寫「無」。只輸出這幾行。\n\n【筆記】\n" + listed + "\n\n【逐字稿】\n" + numbered_text(block))


ANSWER_ROW = re.compile(r"^\s*[-*•・]?\s*(?:筆記)?\s*第?\s*(\d{1,2})\s*條?\s*[.、:：)）]\s*(.*?)\s*$")


def parse_attribution(raw, count, source=""):
    """標人那一步的回答 → 每條筆記的行號（None＝沒說、[]＝有寫但認不得）。格式壞掉只會讓那幾條不標人。"""
    out = [None] * count
    seen = set()
    for line in strip_model_output(raw).splitlines():
        m = ANSWER_ROW.match(line.translate(FULLWIDTH))
        if not m:
            continue
        i, rest = int(m.group(1)), m.group(2).strip().rstrip("。.")
        if not 1 <= i <= count or i in seen:
            continue
        seen.add(i)
        if not rest or "無" in rest[:2]:
            continue
        if BARE_NUMS.fullmatch(rest):
            rest = "［" + re.sub(r"^\s*第|行\s*$", "", rest).strip() + "］"
        out[i - 1] = split_citations(rest, "")[1]
        if out[i - 1] is None:
            out[i - 1] = []
    return out


# 引用行號。認得的格式：［3］ [3,4] 【3-5】 （3） (1,3) [L1] (行2) （第 3 行） 第2行 ［２］；放在句首、句中、句尾都可以
FULLWIDTH = str.maketrans("０１２３４５６７８９，－", "0123456789,-")
CITE_NUMS = r"\d{1,3}(?:\s*(?:[,，、]|[-–~～]|到)\s*\d{1,3})*"
CITE_MARK = re.compile(r"\s*(?:[［\[【〔（(]\s*(?:第|行|[Ll](?:ine)?\s*)?\s*(" + CITE_NUMS + r")\s*行?\s*[］\]】〕）)]"
                       r"|第\s*(" + CITE_NUMS + r")\s*行)")
# 認不得、但看起來是標記的括號（只有英數與符號、含數字、放在句首或句尾、逐字稿原文沒有）：拿掉，這一點不標人
ODD_MARK = re.compile(r"^\s*([［\[【〔（(][\x21-\x7e\s行第號]{1,14}[］\]】〕）)])|([［\[【〔（(][\x21-\x7e\s行第號]{1,14}[］\]】〕）)])\s*[。.]?\s*$")
ODD_INSIDE = re.compile(r"\s*(?:[A-Za-z#:：行第]{0,6}\s*)?\d[\d\s,，、\-–~～]*(?:\s*[A-Za-z行號]{0,3})?\s*")   # 「20%」「2026 年」不算
# 模型自己寫的說話人稱呼（含寫壞的「話人 1：」「詩人 1：」「該說話人 1：」）：一律拿掉，說話人只由程式掛
BARE_NUMS = re.compile(r"\s*第?\s*" + CITE_NUMS + r"\s*行?\s*")
SPEAKER_PREFIX = re.compile(r"^\s*(?:[^\s：:，。、「」]{0,4}?(?:[說話詩發言講錄音]{1,3}[人者]|人?稱呼)[^：:，。]{0,6}?"
                            r"|(?<![A-Za-z])(?:the\s+)?[Ss]peakers?(?:\s*(?:\d{1,2}|[A-Z]))?|[^\s：:，。、「」]{0,2}?我|未標明|不明)\s*[：:]\s*")
# 句中模型自己補的指稱：中文「說話人 2」「話人 1」，英文「speaker」「Speaker 2」「the speaker」
SPEAKER_WORD = re.compile(r"\s*(?:[說話詩發言講]{1,3}[人者]\s*\d{1,2}"
                          r"|(?<![A-Za-z])(?:[Tt]he\s+)?[Ss]peakers?(?:\s*(?:\d{1,2}|[A-Z])(?![A-Za-z]))?(?![A-Za-z]))\s*")


def split_citations(point, source=""):
    """回傳 (去掉行號的文字, 行號清單)。行號清單：None＝沒有任何行號；[]＝有標記但認不得（這一點不標人）。"""
    point = point.translate(FULLWIDTH) if re.search(r"[［\[【〔（(第].{0,12}[０-９]", point) else point
    nums, found = [], False
    for m in CITE_MARK.finditer(point):
        if m.group(0).strip() in source:   # 逐字稿原文就有的括號數字是內容，不是行號
            continue
        found = True
        for part in re.split(r"[,，、]", m.group(1) or m.group(2)):
            r = re.fullmatch(r"\s*(\d+)\s*(?:[-–~～]|到)\s*(\d+)\s*", part)
            if r and 0 <= int(r.group(2)) - int(r.group(1)) <= 10:
                nums += list(range(int(r.group(1)), int(r.group(2)) + 1))
            elif part.strip().isdigit():
                nums.append(int(part.strip()))
    text = CITE_MARK.sub(lambda m: m.group(0) if m.group(0).strip() in source else "", point)
    for _ in range(2):
        m = ODD_MARK.search(text)
        mark = m and (m.group(1) or m.group(2))
        if not mark or mark in source or not ODD_INSIDE.fullmatch(mark[1:-1]):
            break
        text = text.replace(mark, "", 1)
        found, nums = True, None   # 有標記但認不得：整點不標人
    text = re.sub(r"\s+([。！？，；])", r"\1", text).strip()
    if not found:
        return text, None
    return text, (nums or [])


def strip_speaker_prefix(text):
    """拿掉模型自己寫的稱呼開頭；回傳 (文字, 有沒有拿掉)。"""
    stripped = False
    for _ in range(3):  # 「話人稱呼：說話人 1：」這種疊了兩層的也要拿乾淨
        m = SPEAKER_PREFIX.match(text)
        if not m:
            break
        text, stripped = text[m.end():].strip(), True
    return text, stripped


def scrub_speaker_words(text, source):
    """句中還有模型自己補的「說話人 2」「話人 1」「speaker」（逐字稿原文沒有）：換成「有人」，內容照留。"""
    low = source.lower()

    def fix(m):
        return m.group(0) if m.group(0).strip().lower() in low else "有人"
    return SPEAKER_WORD.sub(fix, text).strip()


def overlap_score(a, b):
    a, b = compact(a), compact(b)
    if not a or not b:
        return 0
    return difflib.SequenceMatcher(None, a, b, autojunk=False).find_longest_match(0, len(a), 0, len(b)).size


def attribute_point(text, cites, lines):
    """依引用的行號掛說話人。回傳 (標示或 None, 原因)。
    沒引用、引用不存在、跨了不同人、或引用的那幾行跟這一點的文字明顯對不上（別人的那行重疊多很多）一律不標。"""
    if not lines:
        return None, "no_lines"
    if not cites:
        return None, "no_cite"
    if any(not 1 <= n <= len(lines) for n in cites):
        return None, "bad_cite"
    who = {lines[n - 1]["speaker"] for n in cites}
    if len(who) != 1 or None in who:
        return None, "mixed"
    label = who.pop()
    if names_subject(text, lines):
        return None, "named_subject"
    best = {}
    for line in lines:
        if line["speaker"]:
            best[line["speaker"]] = max(best.get(line["speaker"], 0), overlap_score(text, line["text"]))
    cited = max(overlap_score(text, lines[n - 1]["text"]) for n in cites)
    rival = max([v for k, v in best.items() if k != label] or [0])
    if rival >= 6 and rival >= cited + 4:
        return None, "cite_mismatch"
    return label, "cite"


# 自己說要做：「我會／我要／我來／我去／我這邊／我再…」，也接受中間夾「也、就、再、先、都、還」與時間（「我明天就…」）。
# 「我們…」不算（是一群人）。
SELF_COMMIT = re.compile(r"我(?!們)(?:再|先|[也就都還]?(?:會|要|得|需要|來|去|負責|可以|幫忙|處理|這邊|這裡|回去|馬上|立刻|晚點|等一下"
                         r"|今天|明天|後天|下週|下周|這週|週[一二三四五六日]|周[一二三四五六日]|月底|稍後))")

# 點名交辦時的對象：行首的「小林，」「阿美，」與職稱（財務長、王經理…）。一點的內容以這些人當主詞時，
# 程式掛上的「說話人」很可能是交辦的人而不是那個人，寧可不標。
ADDRESS = re.compile(r"(?:^|[。！？\n])\s*([\u4e00-\u9fffA-Za-z]{2,4})\s*[，,]")
NOT_A_NAME = {"好的", "對啊", "好啊", "可以", "收到", "了解", "所以", "但是", "不過", "我同意", "沒問題", "其實", "然後", "另外", "因為",
              "如果", "是的", "今天", "這個", "那個", "那就", "我覺得", "首先", "最後", "謝謝", "大家", "各位", "我們", "你們", "對對",
              "沒錯", "那我", "好那", "嗯嗯", "OK", "Ok", "ok", "總之", "接著", "還有", "就是", "我想", "老實說"}
TITLE = re.compile(r"[\u4e00-\u9fff]{0,2}(?:先生|小姐|經理|總監|總經理|老師|董事長|執行長|財務長|技術長|營運長|主任|主管|老闆|同學|學長|學姐)|"
                   r"(?:小|阿|老)[\u4e00-\u9fff](?=[，,、需要會將已確認表示說回答答應負責同意提到指出認為建議])")


def named_people(lines):
    names = set()
    for line in lines:
        for m in ADDRESS.finditer(line["text"]):
            if m.group(1) not in NOT_A_NAME:
                names.add(m.group(1))
        for m in TITLE.finditer(line["text"]):
            names.add(m.group(0))
    return names


def names_subject(text, lines):
    """這一點是不是以逐字稿裡被點名的人、或職稱開頭（當主詞）。"""
    head = text.lstrip("「『（( ")
    return any(head.startswith(n) for n in named_people(lines)) or bool(TITLE.match(head))


def attribute_action(text, cites, lines):
    """待辦只在「引用的是同一個人、而且那幾行是他自己說要做」時標人（別人被要求的待辦看不出是誰要做，不標）。"""
    label, why = attribute_point(text, cites, lines)
    if not label:
        return None, why
    if not any(SELF_COMMIT.search(lines[n - 1]["text"]) for n in cites):
        return None, "not_self_commitment"
    return label, why


# 這一塊有沒有可能有待辦（沒有就不多問模型一次）。只是省一次呼叫的粗篩，真正「算不算待辦」由 action_prompt 的定義決定，
# 所以寧可放寬：「我……會／來／去／再／就」「……前會／前要」這種自己說要做的講法也算（2026-11-23 補：「我今天下班前會整理好」
# 「我今天晚上就修」原本整段沒問）。
ACTION_CUES = re.compile(r"負責|我會|我們會|請大家|請各位|麻煩|待辦|Action Item|action item|下週|下周|之前要|記得要|回去之後|回去要|這個禮拜|這週|本週|請你|你們要|大家要"
                         r"|我[^，,。？?！!\n]{0,10}(?:會|來|去|再|就)|前(?:會|要)|月底|明天"
                         r"|(?i:\bplease\b|\bwill\b|\bneed to\b|\bfollow up\b|\bby (?:mon|tues|wednes|thurs|fri|satur|sun)day\b|\bby tomorrow\b)")




def action_prompt(text):
    """待辦的定義講清楚（2026-11-23）：會後才做的具體工作或約定才算；當場就在做的事（試錄、測功能、叫對方現在講幾句、陪聊）、
    閒聊、玩笑、感想都不算。「誰」只寫逐字稿裡的名字或職稱，看不出來就不寫（不寫「你」「我」）。"""
    return ("以下是一場演講或會議逐字稿中的一小段。請找出其中「明確說出誰要做什麼事」的待辦：會議結束之後才要去做的具體工作或約定，"
            "例如某人說自己會在什麼時候前做好某件事、或要求某人去做某件事。\n"
            "下面這些都不是待辦，不要列：當場正在做的事（例如測試錄音、試用功能、叫對方現在講幾句話、陪人聊天、問問題）、"
            "閒聊與玩笑、感想、建議的理由、舉例、報告已經發生的事。\n"
            "每項一行，以「- 」開頭，格式為「誰：要做的事」；「誰」只寫逐字稿裡出現的名字或職稱，看不出是誰就只寫要做的事，"
            "不要寫「你」「我」「他」。只能用這一段出現的內容，不要推測；沒有待辦就只回覆「無」。\n\n【逐字稿】\n" + text)


# 「當場說話／過來」與「有沒有說要做什麼」的判斷在 action_rules.py（可以單獨測，判準寫在檔頭）。


# 模型寫在待辦前面的「誰：」只是代名詞或泛稱時，拿掉（待辦的人由程式依說話者掛，認不出就不標）
PRONOUN_PREFIX = re.compile(r"^\s*(?:你|妳|您|你們|妳們|他|她|他們|她們|我們|大家|各位|有人|對方|某人|這人|那人|此人|所有人|全員|雙方|團隊|"
                            r"我這邊|我那邊|這邊|那邊|本人|自己|[一-鿿]|"
                            r"說話者|發言者|講者|主講人|主持人|參與者|與會者)\s*[：:]\s*")


def clean_action(item, source):
    """待辦的文字：拿掉模型自己寫的稱呼（「說話人 1：」「我：」「你：」「大家：」）。「小林：」這種寫了名字的，名字要真的在逐字稿裡
    才留（那是點名交辦，內容的一部分）；逐字稿裡沒有的名字也拿掉。回傳 (文字, 有沒有拿掉)。"""
    text, stripped = tidy_point(item, source)
    for _ in range(2):
        m = PRONOUN_PREFIX.match(text)
        if m:
            text, stripped = text[m.end():].strip(), True
            continue
        m = NAMED_PREFIX.match(text)
        who = m.group(0)[:-1].strip() if m else ""
        # 逐字稿裡沒有的名字、或只是稱呼（寶貝、老闆、親愛的…，name_guess.is_generic）都不是能掛在待辦上的人
        if m and (compact(who) not in compact(source) or name_guess.is_generic(who)):
            text, stripped = text[m.end():].strip(), True
            continue
        break
    return text, stripped


def action_start(text, segments, lo, hi, src=None):
    """這條待辦在錄音裡從第幾秒講起：在這一塊的時間範圍內（有根據的行就只看那幾行），找跟它共用最長一段字（至少 6 個字）的那一句，
    取那一句的開始時間；對不到就 None（不硬給）。"""
    body = NAMED_PREFIX.sub("", text, count=1) if NAMED_PREFIX.match(text) else text
    pool = [sg for sg in segments if not sg.get("failed") and sg["end"] > lo - 0.01 and sg["start"] < hi + 0.01]
    if src:
        cited = [sg for sg in pool if any(sg["start"] < b - 0.01 and sg["end"] > a + 0.01 and (not where or sg.get("source") == where)
                                          for a, b, where in src)]
        pool = cited or pool
    best, score = None, 0
    for sg in sorted(pool, key=lambda x: x["start"]):
        n = overlap_score(body, sg.get("text") or "")
        if n > score:
            best, score = sg, n
    return round(best["start"], 2) if best is not None and score >= 6 else None


TASK_LEAD = re.compile(r"^(?:(?:負責|需要|必須|記得|要|得|去|來|幫忙|幫|先|再|會|請|麻煩)\s*)+")


def action_grounded(body, source):
    """待辦要用這一段自己的字寫成：數字與英文都在原文（ungrounded），至少一段連續 4 個字（整句不到 4 個字就整句）照抄，而且八成的漢字原文裡都有；
    每個字都在原文、只是換了順序的，連續 3 個字就夠；三個字以內的短待辦每個字都在原文就夠；純英文要三個字以上、每個字都在原文。
    （2026-11-23 起不再要求句子裡有「要／會／請」：模型照定義改寫成「整理競品比較表」這種短句時沒有這些字，但它是真的待辦；
    算不算待辦交給提示的定義，這裡只擋模型自己編出來的內容。）"""
    if ungrounded(body, source):
        return False
    # 模型常在前面加「負責、要、需要、得…」（「買票」→「負責買票」）：這些字不算內容，拿掉再比對
    trimmed = TASK_LEAD.sub("", body)
    body = trimmed if any("一" <= ch <= "鿿" for ch in trimmed) else body
    han = [ch for ch in body if "一" <= ch <= "鿿"]
    if not han:
        return action_rules.has_task(body)   # 純英文：每個英文字都在原文（ungrounded 已經查過），而且至少三個字
    cover = sum(1 for ch in han if ch in source) / len(han)
    if len(han) <= 3 and cover == 1:
        return True   # 「訂位」「買票」：短的待辦，每個字都在這一塊裡出現過就算有根據
    if cover == 1 and share_run(body, source, min(3, len(han))):
        return True   # 每個字都是原文的字、只是換了順序（「報價單…寄給客戶」→「寄報價單」）
    return cover >= 0.8 and share_run(body, source, min(4, len(han)))


def share_run(a, b, size=6):
    m = difflib.SequenceMatcher(None, compact(a), compact(b), autojunk=False).find_longest_match(0, len(compact(a)), 0, len(compact(b)))
    return m.size >= size


def tidy_point(item, source):
    """模型自己寫的稱呼開頭與「說話人 2」「speaker」這類指稱：拿掉或換成「有人」。分不分人都一樣做，點數才對得上。"""
    text, stripped = strip_speaker_prefix(item)
    return scrub_speaker_words(text, source), stripped


NAMED_PREFIX = re.compile(r"^\s*[^\s：:，。、「」]{1,6}\s*[：:]")


def summarize_block(block, generate, convert=None, want_actions=True, kind=None):
    """第一層：一塊 → 重點（最多 4 點）。回傳 dict，含被丟掉的點與原因。
    整理這一步分不分人完全一樣（同一個提示、同一套篩選），所以點數一定對得上。
    塊有 lines（這場有分出說話人）時，再多問一次「每條根據哪幾行」，程式依行號掛說話人，
    結果放在 point_speakers／action_speakers（跟 points／actions 一一對應，None 是不標人）。這一步只加標示，不刪任何一點。"""
    result = {"index": block["index"], "start": block["start"], "end": block["end"], "points": [], "dropped": [],
              "actions": [], "status": "ok", "attempts": 0}
    lines = block.get("lines")
    points, valid = [], False
    for strict in (False, True):
        result["attempts"] += 1
        try:
            raw = generate(BLOCK_SYSTEM, block_prompt(block["text"], strict, kind=kind), 400)
        except Exception as exc:
            result.update(status="error", error=f"{type(exc).__name__}: {exc}")
            return result
        points, valid = parse_points(raw, convert)
        if valid:
            break
    if not valid:
        result["status"] = "bad_format"
        return result
    seen, stripped_flags = [], []
    for item in points[:4]:
        point, stripped = tidy_point(item, block["text"])
        why = keep_point(point, block["text"])
        if not why and any(difflib.SequenceMatcher(None, point, s).ratio() >= 0.85 for s in seen):
            why = "duplicate"
        if why:
            result["dropped"].append({"point": point, "reason": why})
            continue
        seen.append(point)
        result["points"].append(point)
        stripped_flags.append(stripped)
    if want_actions and ACTION_CUES.search(block["text"]):
        try:
            raw = generate(BLOCK_SYSTEM, action_prompt(block["text"]), 300)
            items, ok = parse_points(raw, convert)
            for item in items[:3]:
                body = clean_action(item, block["text"])[0]   # 「說話人 1：」「你：」這種稱呼不算內容，檢查看的是後面那句
                if NAMED_PREFIX.match(body):
                    body = NAMED_PREFIX.sub("", body, count=1).strip()
                if ok and not action_rules.has_task(body):
                    result["dropped"].append({"point": item, "reason": "action_no_task"})   # 「5分」這種沒說要做什麼
                elif ok and action_rules.on_the_spot(body, action_rules.source_line(body, block["text"])):
                    result["dropped"].append({"point": item, "reason": "action_talk_now"})
                elif ok and action_grounded(body, block["text"]) and len(body) <= 120:
                    result["actions"].append(item)
                else:
                    result["dropped"].append({"point": item, "reason": "action_ungrounded"})

        except Exception as exc:
            result["action_error"] = f"{type(exc).__name__}: {exc}"
    if lines:
        label_block(result, block, generate, convert, stripped_flags)
    else:
        result["actions"] = [clean_action(a, block["text"])[0] for a in result["actions"]]
    return result


def label_block(result, block, generate, convert, stripped_flags):
    """第二步：替已經定案的每條筆記問行號、依行號掛說話人。出錯或看不出來就不標，內容一律不動、不刪。"""
    lines = block["lines"]
    shown = []   # 待辦要給模型看去掉「誰：」的那一句，對行號比較準
    for a in result["actions"]:
        shown.append(clean_action(a, block["text"])[0])
    notes = result["points"] + shown
    result.update(point_speakers=[None] * len(result["points"]), action_speakers=[None] * len(result["actions"]), attribution=[],
                  point_src=[None] * len(result["points"]), action_src=[None] * len(result["actions"]))

    def src(cited):   # 標了人的那一點根據哪幾行（時間與哪條聲音）：之後改句子歸屬時用來重算，不再叫模型
        return [lines[n - 1].get("span") for n in cited or [] if 1 <= n <= len(lines) and lines[n - 1].get("span")]
    if not notes:
        return
    try:
        raw = generate(ATTR_SYSTEM, attribution_prompt(block, notes), 200)
        cites = parse_attribution(raw, len(notes), block["text"])
        error = None
    except Exception as exc:
        cites, error = [None] * len(notes), f"{type(exc).__name__}: {exc}"
    for i, point in enumerate(result["points"]):
        label, how = attribute_point(point, cites[i], lines) if not error else (None, "attr_error")
        result["point_speakers"][i] = label
        result["point_src"][i] = src(cites[i]) if label else None
        result["attribution"].append({"kind": "point", "cites": cites[i], "speaker": label, "how": how,
                                      "stripped_prefix": stripped_flags[i] if i < len(stripped_flags) else False})
    for j, action in enumerate(result["actions"]):
        k = len(result["points"]) + j
        text, stripped = clean_action(action, block["text"])
        if error:
            label, how = None, "attr_error"
        elif NAMED_PREFIX.match(text):
            label, how = None, "named_in_text"   # 模型寫了「小林：…」，那是別人的待辦，不再掛人
        else:
            label, how = attribute_action(text, cites[k], lines)
        # 有分人的場次，「我」是麥克風那一位的標示：模型猜的「我：」「說話人 1：」一律拿掉，只留程式掛的
        result["actions"][j] = text
        result["action_speakers"][j] = label
        result["action_src"][j] = src(cites[k]) if label else None
        result["attribution"].append({"kind": "action", "cites": cites[k], "speaker": label, "how": how, "stripped_prefix": stripped})
    if error:
        result["attribution_error"] = error


def with_speaker(text, label):
    return f"{label}：{text}" if label else text


GROUP_SYSTEM = ("你是演講與會議的筆記整理助手。只做歸類，不新增、不改寫內容。一律使用台灣繁體中文。")


def group_prompt(points):
    lines = "\n".join(f"{i + 1}. {p}" for i, p in enumerate(points))
    return ("以下是依時間順序列出的要點，每行前面有編號。請把它們歸成 2 到 4 個小標：每個小標寫一個簡短的標題（12 個字內，不要標點），"
            "並列出屬於該標題的要點編號（連續、照順序，每個編號只能出現一次，全部編號都要分到）。格式固定如下，一個小標一行，只輸出這些行：\n"
            "## 標題｜1,2,3\n\n【要點】\n" + lines)


def parse_groups(raw, count, convert=None):
    """回傳 [{"title","members":[0-based…]}]；格式不對回 []。"""
    groups, taken = [], set()
    for line in strip_model_output(raw).splitlines():
        m = re.match(r"^\s*#*\s*(.+?)\s*[｜|│丨]\s*([\d,，、\s\-~–到至]+?)\s*$", line)
        if not m:
            continue
        members = []
        for part in re.split(r"[,，、\s]+", m.group(2).strip()):
            r = re.fullmatch(r"(\d+)\s*[-~–到至]\s*(\d+)", part)
            nums = range(int(r.group(1)), int(r.group(2)) + 1) if r else ([int(part)] if part.isdigit() else [])
            for n in nums:
                if 1 <= n <= count and n - 1 not in taken:
                    taken.add(n - 1)
                    members.append(n - 1)
        title = to_traditional(m.group(1).strip().strip("*").strip(), convert)
        title = re.sub(r"^[\d.、)）\s]+", "", title).strip("：:。，、 ")
        if members:
            groups.append({"title": title, "members": sorted(members)})
    # 沒分到的要點跟著前一個有分到的要點走，不丟
    if groups:
        owner = {m: gi for gi, g in enumerate(groups) for m in g["members"]}
        for i in range(count):
            if i not in owner:
                prev = [owner[j] for j in range(i - 1, -1, -1) if j in owner]
                gi = prev[0] if prev else 0
                groups[gi]["members"].append(i)
                owner[i] = gi
        for g in groups:
            g["members"].sort()
        groups.sort(key=lambda g: g["members"][0])
    return groups


def group_points(points, generate, convert=None, per_group=GROUP_POINTS):
    """第二層：要點照順序分組（每組約 15 到 20 點），讓模型歸成小標。回傳 (sections, notes)。
    要點文字一律沿用第一層、原樣不改；模型只決定標題與歸屬。"""
    sections, notes = [], []
    for g0 in range(0, len(points), per_group):
        chunk = points[g0:g0 + per_group]
        texts = [p["text"] for p in chunk]
        raw, groups = None, []
        for attempt in (1, 2):
            try:
                raw = generate(GROUP_SYSTEM, group_prompt(texts), 500)
            except Exception as exc:
                notes.append(f"group {g0 // per_group} error {type(exc).__name__}: {exc}")
                break
            groups = parse_groups(raw, len(texts), convert)
            if groups:
                break
        if not groups:
            notes.append(f"group {g0 // per_group} bad_format -> 以時間分段")
            groups = [{"title": "", "members": list(range(len(texts)))}]
        for g in groups:
            members = [chunk[i] for i in g["members"]]
            title = g["title"]
            joined = "\n".join(m["text"] for m in members)
            if not title or len(title) > 20 or ungrounded(title, joined):
                if title:
                    notes.append(f"heading dropped: {title}")
                title = ""
            uniq = []
            for m in members:
                if not any(difflib.SequenceMatcher(None, m["text"], u["text"]).ratio() >= 0.85 for u in uniq):
                    uniq.append(m)
            if sections and title and sections[-1]["title"] == title:
                sections[-1]["points"].extend(uniq)
            else:
                sections.append({"title": title, "start": members[0]["start"], "points": uniq})
    for i, s in enumerate(sections):
        if not s["title"]:
            s["title"] = f"{clock(s['start'])} 之後"
    return sections, notes


OVERVIEW_SYSTEM = "你是演講與會議的筆記整理助手。只能使用給你的小標與要點，不加入沒有出現的資訊或評論。一律使用台灣繁體中文。"


def overview_prompt(sections, kind=None):
    lines = []
    for s in sections:
        lines.append(f"小標：{s['title']}")
        lines += [f"- {p['text']}" for p in s["points"][:2]]
    body = "\n".join(lines)
    if len(body) > 2400:
        body = "\n".join(f"小標：{s['title']}\n- {s['points'][0]['text']}" for s in sections if s["points"])[:2400]
    if kind == "talk":
        return ("以下是一段內容（一個人在講）各段的小標與要點。請用三到五句話寫出「這段內容在講什麼」：只能用下面出現的內容，"
                "數字與英文名稱要照原文，不要加入評論。" + TALK_NAMING + "直接輸出一段文字，不要標題、不要清單。\n\n" + body)
    return ("以下是一場演講或會議各段的小標與要點。請用三到五句話寫出「這場在講什麼」：只能用下面出現的內容，"
            "數字與英文名稱要照原文，不要加入評論。直接輸出一段文字，不要標題、不要清單。\n\n" + body)


def make_overview(sections, generate, convert=None, kind=None):
    """回傳 (文字, 說明)。模型的概述對不上就改用小標組成的保底句。"""
    all_text = "\n".join(p["text"] for s in sections for p in s["points"]) + "\n" + "\n".join(s["title"] for s in sections)
    note = None
    try:
        text = to_traditional(strip_model_output(generate(OVERVIEW_SYSTEM, overview_prompt(sections, kind=kind), 400)), convert)
        text = re.sub(r"^[#*\s]*(這場在講什麼|這段內容在講什麼|概述|摘要)[：:\s]*", "", text).strip()
        sentences = [s for s in re.split(r"(?<=[。！？])", text) if s.strip()]
        if "\n- " in text or text.startswith("-"):
            note = "overview_is_list"
        elif not 2 <= len(sentences) <= 7:
            note = f"overview_sentences={len(sentences)}"
        elif ungrounded(text, all_text):
            note = "overview_ungrounded:" + "|".join(ungrounded(text, all_text)[:4])
        else:
            return text, None
    except Exception as exc:
        note = f"overview_error {type(exc).__name__}: {exc}"
    titles = [s["title"] for s in sections if not s["title"].endswith("之後")][:5]
    whole = "這段內容" if kind == "talk" else "這場"
    if titles:
        return f"{whole}{'' if kind == 'talk' else '內容'}主要談到：" + "、".join(titles) + "。詳細內容請看下面的重點與逐字稿。", note
    return f"{whole}的重點請看下面的整理與逐字稿。", note


# ---------------------------------------------------------------- 自動標題（2026-11-23；第四批 2026-11-23 收緊）
#
# 使用者沒有自己取標題時，整理完重點之後取一個 6～14 字的短標題。只在「真的有事」的場次取（有待辦，或重點講到決定）；
# 標題裡每個有內容的詞都要在逐字稿原文裡出現過（不跟模型自己寫的概述、重點比）。取不出就維持「會議記錄 日期 時間」。
# 開關：AUTO_TITLE（預設值）、環境變數 OWNVOICE_MEETING_AUTO_TITLE=1／0、個人設定 personal-profile.json 的 meeting.auto_title（true／false）。

AUTO_TITLE = False   # 第四批評測：題庫沒到零編造前預設關（見 docs/MEETING.md）
TITLE_SYSTEM = "你替會議記錄取標題。只能用對話裡出現過的詞，不概括、不加入沒有出現的資訊。一律使用台灣繁體中文。"
TITLE_MIN, TITLE_MAX = 6, 14
TITLE_EMPTY = re.compile(r"會議|討論|記錄|紀錄|分享|交流|閒聊|聊天|對話|事項|相關|內容|議題|檢討|報告|說明")
TITLE_BANNED = re.compile(r"會議|討論|記錄|紀錄")   # 標題本來就是一場會議的記錄，這幾個字出現就是空話
TITLE_GLUE = set("與和的及跟、之在把到")             # 標題裡的虛詞、連接詞：不算「有內容的詞」
DECIDED = re.compile(r"決定|確定|定案|同意|改成|改到|改為|延到|延後|提前|取消|先.{1,8}再|預計|負責|下週|下禮拜|明天|月底|週[一二三四五六日]前|之前|前要|前會|就這樣|就先")


def auto_title_enabled(profile=None):
    env = os.environ.get("OWNVOICE_MEETING_AUTO_TITLE")
    if env in ("0", "1"):
        return env == "1"
    if isinstance(profile, dict) and isinstance(profile.get("meeting_auto_title"), bool):
        return profile["meeting_auto_title"]
    return AUTO_TITLE


def worth_a_title(sections, actions):
    """真的有事才取標題：有待辦，或重點裡講到決定、時間、誰負責。閒聊、測試錄音、自言自語維持預設。"""
    if actions:
        return True
    return any(DECIDED.search(p["text"]) for s in sections for p in s["points"])


def title_prompt(overview, sections, transcript=""):
    lines = [f"這場在講什麼：{overview}"] if overview else []
    for s in sections[:6]:
        lines += [f"- {p['text']}" for p in s["points"][:2]]
    body = "\n".join(lines)[:900]
    talk = (transcript or "")[:1500]
    return ("以下是一場會議的重點與對話。請取一個標題，讓人一看就知道這場決定了什麼事。\n"
            f"規則：{TITLE_MIN} 到 {TITLE_MAX} 個字；只用對話裡出現過的詞，照抄原話的詞，不要換說法、不要概括；"
            "不要加「安排」「方案」「策略」「展望」「討論」「會議」這類收尾詞；不要句號、不要引號。\n"
            "只輸出標題本身。\n\n" + body + ("\n\n對話：\n" + talk if talk else ""))


def title_unfound(text, transcript):
    """標題裡在逐字稿原文找不到的詞（空的＝每個詞都在）。漢字：每個字（虛詞除外）都要跟標題裡相鄰的字組成一個逐字稿裡有的兩字詞；
    英文單字與數字：要在原文出現過（不分大小寫）。"""
    src = transcript or ""
    low = src.lower()
    missing = []
    for word in re.findall(r"[A-Za-z][A-Za-z'’.-]*|\d+(?:\.\d+)?", text):
        if word.lower().strip(".") not in low:
            missing.append(word)
    for run in re.findall(r"[\u4e00-\u9fff]+", text):
        covered = [ch in TITLE_GLUE for ch in run]
        for i in range(len(run) - 1):
            if run[i:i + 2] in src:
                covered[i] = covered[i + 1] = True
        bad, cur = [], ""
        for ch, ok in zip(run, covered):
            if ok:
                if cur:
                    bad.append(cur)
                cur = ""
            else:
                cur += ch
        if cur:
            bad.append(cur)
        missing += bad
    return missing


def clean_title(raw, transcript, convert=None):
    """模型取的標題 → 像樣的就回傳，不像樣就回 (None, 原因)。transcript：只拿逐字稿原文比對。"""
    text = to_traditional(strip_model_output(raw or ""), convert).strip().splitlines()[0] if (raw or "").strip() else ""
    text = re.sub(r"^[#*\s]*(?:標題|題目|Title)[：:\s]*", "", text, flags=re.I)
    text = text.strip(" \t「」『』\"'“”‘’《》【】[]()（）*#")
    text = re.sub(r"[。．.！!]+$", "", text).strip().strip(" \t「」『』\"'“”‘’《》【】[]()（）*#")
    if not text:
        return None, "empty"
    if "。" in text or "\n" in text:
        return None, "sentence"
    size = len(re.sub(r"\s+", "", text))
    if not TITLE_MIN <= size <= TITLE_MAX:
        return None, f"length={size}"
    if TITLE_BANNED.search(text) or len(re.sub(r"\s+", "", TITLE_EMPTY.sub("", text))) < 4:
        return None, "generic"
    missing = title_unfound(text, transcript)
    if missing:
        return None, "unfound:" + "|".join(missing[:3])
    return text, None


def make_title(overview, sections, generate, convert=None, transcript="", actions=()):
    """回傳 (標題或 None, 原因)。transcript：這場逐字稿的原文（唯一的比對依據）；actions：這場的待辦。"""
    if not sections and not overview:
        return None, "no_content"
    if not worth_a_title(sections, actions):
        return None, "no_decision"
    try:
        raw = generate(TITLE_SYSTEM, title_prompt(overview, sections, transcript), 40)
    except Exception as exc:
        return None, f"error {type(exc).__name__}"
    return clean_title(raw, transcript, convert)


# ---------------------------------------------------------------- 輸出

def merge_breaks(breaks, within=10.0):
    """各條聲音的缺口（同一次當掉，兩條差不多同時）合成一個。每筆是 (第幾秒, 中斷幾秒[, 有沒有讀不出來的錄音檔])。"""
    out = []
    for b in sorted(breaks, key=lambda x: x[0]):
        at, seconds, bad = b[0], b[1], (b[2] if len(b) > 2 else False)
        if out and at - out[-1][0] <= within:
            out[-1] = (out[-1][0], out[-1][1] if out[-1][1] is not None else seconds, out[-1][2] or bad)
            continue
        out.append((at, seconds, bad))
    return [b if b[2] else b[:2] for b in out]


def spoken_length(seconds):
    s = int(round(seconds))
    if s < 60:
        return f"{s} 秒"
    m = s // 60
    return f"{m // 60} 小時" + (f" {m % 60} 分鐘" if m % 60 else "") if m >= 60 else f"{m} 分鐘"


def break_line(at, seconds, bad=False):
    how = f"中斷約 {spoken_length(seconds)}" if seconds else "中斷了一段時間"
    note = "；中間有一段錄音檔損壞、讀不出來，這段沒有內容" if bad else ""
    return f"[{clock(at)}] （錄音{how}：原聲重新開啟後接著錄同一場{note}）"


def format_transcript_md(paragraphs, multi_source=False, labels=None, speaker_label=None, breaks=None, raw_breaks=None):
    """有 speaker_label（段落 → 「說話者 1」或名字）時：每一段開頭都標是誰（同一個人連續好幾段也每段都標，
    單獨複製一段出去也看得出是誰說的）。
    breaks：當掉後接著錄的缺口 [(第幾秒, 中斷幾秒)]，在那個時間點插一行說明。"""
    labels = labels or {}
    lines = []
    pending = sorted([(b[0], break_line(*b)) for b in breaks or []] + [(float(a), str(t)) for a, t in raw_breaks or []],
                     key=lambda x: x[0])
    for p in paragraphs:
        while pending and pending[0][0] <= p["start"]:
            lines.append(pending.pop(0)[1])
        speaker = speaker_label(p) if speaker_label and not p.get("failed") else None
        if speaker:
            who = f"{speaker}："
        else:
            who = f"（{labels.get(p['source'], p['source'])}）" if multi_source else ""
        lines.append(f"[{clock(p['start'])}] {who}{p['text']}")
    lines += [b[1] for b in pending]
    return "\n\n".join(lines) + ("\n" if lines else "")


def format_highlights_md(title, overview, sections, actions, failed_blocks, ok, speakers_line=None):
    out = [f"# 重點整理：{title}", ""]
    if speakers_line:
        out += [speakers_line, ""]
    if not ok:
        out += [FALLBACK_NOTE.replace("逐字稿在下面", "逐字稿在「逐字稿.md」"), ""]
        for s in sections:   # 整理沒做成時只會有「你記的」（使用者錄音時的隨手記）；舊場次這裡是空的
            out += [f"### {s['title']}", ""] + [f"- {p['text']}" for p in s["points"]] + [""]
        return "\n".join(out)
    out += ["## 這場在講什麼", "", overview, "", "## 重點", ""]
    for s in sections:
        out += [f"### {s['title']}", ""] + [f"- {p['text']}" for p in s["points"]] + [""]
    if failed_blocks:
        spans = "、".join(f"{clock(b['start'])}–{clock(b['end'])}" for b in failed_blocks[:8])
        out += [f"有 {len(failed_blocks)} 段沒有整理出重點（{spans}），請看逐字稿。", ""]
    if actions:
        out += ["## 要做的事", ""] + [f"- {a}" for a in actions] + [""]
    return "\n".join(out)


def format_minutes_md(title, when, length, overview, sections, actions, failed_blocks, ok, transcript_md, speakers_line=None):
    out = [f"# {title}", "", f"- 時間：{when}", f"- 長度：{length}"]
    if speakers_line:
        out.append(f"- {speakers_line}")
    out.append("")
    if ok:
        out += ["## 這場在講什麼", "", overview, "", "## 重點", ""]
        for s in sections:
            out += [f"### {s['title']}", ""] + [f"- {p['text']}" for p in s["points"]] + [""]
        if failed_blocks:
            spans = "、".join(f"{clock(b['start'])}–{clock(b['end'])}" for b in failed_blocks[:8])
            out += [f"有 {len(failed_blocks)} 段沒有整理出重點（{spans}），請看逐字稿。", ""]
        if actions:
            out += ["## 要做的事", ""] + [f"- {a}" for a in actions] + [""]
    else:
        out += ["## 重點", "", FALLBACK_NOTE + "。", ""]
        for s in sections:   # 整理沒做成時只會有「你記的」（使用者錄音時的隨手記）；舊場次這裡是空的
            out += [f"### {s['title']}", ""] + [f"- {p['text']}" for p in s["points"]] + [""]
    out += ["## 逐字稿", "", transcript_md.rstrip("\n"), ""]
    return "\n".join(out)


NOTES_VERSION = 1


def user_note_line(point):
    """「你記的」一點在 md 裡的樣子：前面是錄音第幾分幾秒（跟逐字稿同一種寫法）；對不到錄音時退回按下的牆上時刻。
    多行的隨手記，接續行縮排兩格，留在同一個清單項目裡。"""
    start, wall = point.get("start"), point.get("wall")
    if isinstance(start, (int, float)) and not isinstance(start, bool) and start >= 0:
        head = f"[{clock(start)}] "
    else:
        try:
            head = f"[{datetime.fromtimestamp(float(wall)).strftime('%H:%M:%S')} 記下] "
        except (TypeError, ValueError, OverflowError, OSError):
            head = ""
    return head + str(point.get("text") or "").replace("\n", "\n  ")


def render_documents(folder, title, when, length, paragraphs, notes, speakers):
    """用存好的段落、筆記與說話人資料寫出 逐字稿.md、重點.md、會議記錄.md（不跑辨識、不叫模型）。
    說話人顯示成名字（有的話）；改名字之後重新呼叫這個就好。"""
    folder = Path(folder)
    display = meeting_speakers.display_labels(speakers)
    speaker_label = (lambda p: display.get(p.get("speaker"))) if display else None
    transcript_md = format_transcript_md(paragraphs, multi_source=notes.get("multi_source", False), labels={"mic": "麥克風", "system": "電腦聲音"},
                                         speaker_label=speaker_label, breaks=[tuple(b) for b in notes.get("breaks") or []],
                                         raw_breaks=notes.get("raw_breaks"))
    if not paragraphs:
        transcript_md = "（沒有辨識到說話內容）\n"
    line = meeting_speakers.summary_line(speakers)
    ok = bool(notes.get("ok"))
    sections = [{"title": s["title"], "points": [{"text": with_speaker(p["text"], display.get(p.get("speaker")))} if "wall" not in p
                                                 else {"text": user_note_line(p)} for p in s["points"]]}
                for s in notes.get("sections") or []]
    # 待辦是可以勾的清單：「- [ ] 」還沒做、「- [x] 」勾掉了（check-action 改 notes.json 的 done，再重寫 md）
    actions = [("[x] " if a.get("done") is True else "[ ] ") + with_speaker(a["text"], display.get(a.get("speaker")))
               for a in notes.get("actions") or [] if isinstance(a, dict) and isinstance(a.get("text"), str)]
    failed = notes.get("failed_blocks") or []
    overview = notes.get("overview") or ""
    import meeting_outline
    outline = meeting_outline.get(notes) if ok else None
    atomic_write(folder / "逐字稿.md", transcript_md)
    if outline is not None:
        # 有新整理（0.9.19）：這一場在談什麼、說定的事、誰說要做什麼、照議題、還沒談完的；舊的每 3.5 分鐘重點放最後
        yours = next((s for s in sections if s["title"] == "你記的"), None)
        olds = [s for s in sections if s is not yours]
        try:
            body = meeting_outline.body_lines(outline, paragraphs, display, olds, actions, failed,
                                              {"title": yours["title"], "points": [p["text"] for p in yours["points"]]} if yours else None)
            highlights = "\n".join([f"# 重點整理：{title}", ""] + ([line, ""] if line else []) + body)
            head = [f"# {title}", "", f"- 時間：{when}", f"- 長度：{length}"] + ([f"- {line}"] if line else []) + [""]
            minutes = "\n".join(head + body + ["## 逐字稿", "", transcript_md.rstrip("\n"), ""])
        except Exception as exc:
            # 新骨架寫不出來（新步驟的結果壞了）：記成這一步沒做成，下面照舊版的順序寫，整場照樣成功（0.9.19 第四輪）
            meeting_outline.mark_md_failed(folder, notes, exc)
        else:
            atomic_write(folder / "重點.md", highlights)
            atomic_write(folder / "會議記錄.md", minutes)
            return transcript_md
    atomic_write(folder / "重點.md", format_highlights_md(title, overview, sections, actions, failed, ok, line))
    atomic_write(folder / "會議記錄.md", format_minutes_md(title, when, length, overview, sections, actions, failed, ok, transcript_md, line))
    return transcript_md


def _word_pattern(word):
    edge_l = r"(?<![A-Za-z])" if word[:1].isascii() and word[:1].isalpha() else ""
    edge_r = r"(?![A-Za-z])" if word[-1:].isascii() and word[-1:].isalpha() else ""
    return re.compile(edge_l + re.escape(word) + edge_r)


def _fix_location(segments, fix, line_span):
    """聽錯的寫法在哪一句的哪個位置：只找答話那一行時間範圍內、第一次出現的那一處。找不到回 None。"""
    pat = _word_pattern(fix)
    lo, hi = line_span if line_span else (None, None)
    for i, seg in enumerate(segments):
        if seg.get("failed") or (lo is not None and (seg["end"] <= lo - 0.01 or seg["start"] >= hi + 0.01)):
            continue
        m = pat.search(seg.get("text") or "")
        if m:
            return i, m.start()
    return None


def build_suggestions(speakers, guesses, segments):
    """把推測整理成建議（每位說話人最多一個）：
    names：[{id, speaker, kind（self／addressed／confirmed／asked／voice）, name 或 names（聲音分不出是哪一位時）, lines, at}]
    fixes：[{id, speaker, heard, name, segment, offset, start, end}]（「我是誰？」答的寫法跟設定的名字只差幾個音）"""
    out = {"names": [], "fixes": []}
    taken = set()
    for sp in speakers.get("speakers") or []:
        maybe = [n for n in sp.get("maybe") or [] if n]
        if maybe and not sp.get("name"):
            out["names"].append({"id": f"n{len(out['names']) + 1}", "speaker": sp["id"], "kind": "voice", "names": maybe,
                                 "lines": [], "at": []})
            taken.add(sp["id"])
    by_id = {sp["id"]: sp for sp in speakers.get("speakers") or []}
    for who, g in sorted((guesses or {}).items()):
        sp = by_id.get(who)
        if not sp:
            continue
        if g.get("heard"):
            span = (g.get("at") or [None])[-1]
            loc = _fix_location(segments, g["heard"], tuple(span) if span else None)
            if loc:
                seg = segments[loc[0]]
                out["fixes"].append({"id": f"f{len(out['fixes']) + 1}", "speaker": who, "heard": g["heard"], "name": g["name"],
                                     "segment": loc[0], "offset": loc[1], "start": seg["start"], "end": seg["end"]})
            continue
        if who in taken or sp.get("name"):
            continue
        out["names"].append({"id": f"n{len(out['names']) + 1}", "speaker": who, "kind": g["kind"], "name": g["name"],
                             "lines": g.get("lines") or [], "at": g.get("at") or []})
        taken.add(who)
    return out


def _suggestion_key(g):
    if "heard" in g:
        return ("fix", g.get("heard"), g.get("name"), g.get("offset"), round(float(g.get("start") or 0), 1))
    return ("name", g.get("speaker"), g.get("name"), tuple(g.get("names") or ()))


def carry_over(old, new):
    """重新整理同一場：使用者在畫面上按過「不用」的建議不再問、勾掉的待辦照樣勾著、按過「這不是待辦」的不再列（文字一樣才算同一條）。"""
    if not isinstance(old, dict) or not old:
        return
    dismissed = {_suggestion_key(g) for part in ("names", "fixes") for g in suggestions_of(dict(old)).get(part) or [] if g.get("dismissed")}
    for part in ("names", "fixes"):
        for g in (new.get("suggestions") or {}).get(part) or []:
            if _suggestion_key(g) in dismissed:
                g["dismissed"] = True
    done = {a.get("text") for a in old.get("actions") or [] if isinstance(a, dict) and a.get("done") is True}
    for a in new.get("actions") or []:
        if a.get("text") in done:
            a["done"] = True
    import meeting_outline   # 說定的事、誰說要做什麼：勾掉的照樣勾著、拿掉的不再列（同一句才算）
    meeting_outline.carry_over(old, new)
    # 按過「這不是待辦」的：同一條（文字一樣）不再列，記法也帶過去
    removed = [t for t in old.get("removed_actions") or [] if isinstance(t, str)] if isinstance(old.get("removed_actions"), list) else []
    if removed:
        acts = new.get("actions") or []
        kept = [i for i, a in enumerate(acts) if a.get("text") not in removed]
        new["actions"] = [acts[i] for i in kept]
        new["removed_actions"] = removed
        meeting_outline.reindex_actions(new, kept)
    # 改字提議按過「這個不用改」的（meeting_suggest.dismiss_fix）：帶過去
    if isinstance(old.get("fix_dismissed"), list) and old["fix_dismissed"]:
        new["fix_dismissed"] = old["fix_dismissed"]


def _num(x):
    return isinstance(x, (int, float)) and not isinstance(x, bool)


def _int_like(x):
    return isinstance(x, int) and not isinstance(x, bool) and x >= 0


def suggestions_of(notes):
    """notes.json 裡的建議，壞掉的那幾筆略過（不是物件、少欄位、型別不對）。notes 是 dict 時就地換成整理過的那份，
    之後改 done／applied 再寫回去就會一起存；notes 本身壞掉就回空的。"""
    empty = {"names": [], "fixes": []}
    if not isinstance(notes, dict):
        return empty
    raw = notes.get("suggestions")
    if not isinstance(raw, dict):
        if "suggestions" in notes:
            notes["suggestions"] = empty
        return empty
    names = []
    for g in raw.get("names") if isinstance(raw.get("names"), list) else []:
        if not isinstance(g, dict) or not isinstance(g.get("speaker"), str) or not isinstance(g.get("id"), str):
            continue
        choices = g.get("names") if isinstance(g.get("names"), list) else None
        choices = [c for c in choices or [] if isinstance(c, str) and c.strip()]
        if not choices and not (isinstance(g.get("name"), str) and g["name"].strip()):
            continue
        if choices:
            g["names"] = choices
        g.setdefault("kind", "unknown")
        if not isinstance(g.get("lines"), list):
            g["lines"] = []
        if not isinstance(g.get("at"), list):
            g["at"] = []
        names.append(g)
    fixes = []
    for f in raw.get("fixes") if isinstance(raw.get("fixes"), list) else []:
        if not isinstance(f, dict) or not all(isinstance(f.get(k), str) and f.get(k) for k in ("id", "heard", "name")):
            continue
        if not (_int_like(f.get("segment")) and _int_like(f.get("offset")) and _num(f.get("start")) and _num(f.get("end"))):
            continue
        fixes.append(f)
    clean = {**{k: v for k, v in raw.items() if k not in ("names", "fixes")}, "names": names, "fixes": fixes}
    notes["suggestions"] = clean
    return clean


def apply_fix(folder, fix_id):
    """套用一個寫法建議：只改那一句的那一個位置（先核對那裡真的是聽到的寫法），段落從句子重組，重寫三份 md。"""
    folder = Path(folder)
    transcript, notes = read_json(folder / "transcript.json"), read_json(folder / "notes.json")
    if not transcript or not notes:
        raise RenameError("這場是舊版整理的，請先在原聲選單「重新整理」一次")
    if not isinstance(notes, dict) or not isinstance(transcript, dict):
        raise RenameError("這場的整理檔壞了，請先在原聲選單「重新整理」一次")
    fix = next((f for f in suggestions_of(notes)["fixes"] if f["id"] == fix_id), None)
    if not fix:
        raise RenameError(f"這場沒有「{fix_id}」這個建議")
    if fix.get("applied"):
        raise RenameError("這個建議已經套用過了")
    if fix.get("superseded"):
        raise RenameError("那一句已經整句改過，這個建議對不上了")
    segs = transcript.get("segments") or []
    i, k = fix["segment"], fix["offset"]
    if i >= len(segs) or not isinstance(segs[i], dict) or str(segs[i].get("text") or "")[k:k + len(fix["heard"])] != fix["heard"]:
        raise RenameError("那一句已經被改過，對不上原本聽到的寫法")
    before = segs[i]["text"]
    segs[i]["text"] = before[:k] + fix["name"] + before[k + len(fix["heard"]):]
    import meeting_outline
    meeting_outline.sync_quotes(notes, i, before, segs[i]["text"], [(k, k + len(fix["heard"]))], fix["name"])
    fix["applied"] = True
    transcript["paragraphs"] = [{kk: v for kk, v in p.items() if kk != "parts"} for p in build_paragraphs(segs)]
    write_json(folder / "transcript.json", transcript)
    write_json(folder / "notes.json", notes)
    rerender(folder)
    return {"applied": fix_id, "segment": i}


def unapply_fix(folder, fix_id):
    """復原一個套用過的寫法建議：把那一句那個位置放回原本聽到的寫法（先核對那裡現在是套用後的名字）。"""
    folder = Path(folder)
    transcript, notes = read_json(folder / "transcript.json"), read_json(folder / "notes.json")
    if not transcript or not notes:
        raise RenameError("這場是舊版整理的")
    if not isinstance(notes, dict) or not isinstance(transcript, dict):
        raise RenameError("這場的整理檔壞了，請先在原聲選單「重新整理」一次")
    fix = next((f for f in suggestions_of(notes)["fixes"] if f["id"] == fix_id), None)
    if not fix or not fix.get("applied"):
        raise RenameError(f"「{fix_id}」沒有套用過")
    segs = transcript.get("segments") or []
    i, k = fix["segment"], fix["offset"]
    if i >= len(segs) or not isinstance(segs[i], dict) or str(segs[i].get("text") or "")[k:k + len(fix["name"])] != fix["name"]:
        raise RenameError("那一句已經被改過，對不上")
    before = segs[i]["text"]
    segs[i]["text"] = before[:k] + fix["heard"] + before[k + len(fix["name"]):]
    import meeting_outline
    meeting_outline.sync_quotes(notes, i, before, segs[i]["text"], [(k, k + len(fix["name"]))], fix["heard"])
    fix["applied"] = False
    transcript["paragraphs"] = [{kk: v for kk, v in p.items() if kk != "parts"} for p in build_paragraphs(segs)]
    write_json(folder / "transcript.json", transcript)
    write_json(folder / "notes.json", notes)
    rerender(folder)
    return {"restored": fix_id, "segment": i}


class RenameError(Exception):
    """改名字做不成：訊息是給人看的一句話。code：給畫面判斷的機器代號（2026-11-28 起只有幾種錯有，其餘 None）。"""

    def __init__(self, *args, code=None):
        super().__init__(*args)
        self.code = code


def find_speaker(speakers, who):
    """用編號（mic:S2）、記錄上的稱呼（說話者 2；舊場次寫的「說話人 2」也認得）或名字找到那一位。"""
    key = (who or "").strip().casefold()
    plain = meeting_speakers.plain_label(re.sub(r"\s+", " ", key))
    rows = speakers.get("speakers") or []
    for test in (lambda sp: sp["id"].casefold() == key,
                 lambda sp: sp["label"].casefold() == key or meeting_speakers.plain_label(sp["label"]).casefold() == plain,
                 lambda sp: meeting_speakers.display_name(sp).casefold() == key,
                 lambda sp: (sp.get("name") or "").strip().casefold() == key):
        found = [sp for sp in rows if test(sp)]
        if len(found) == 1:
            return found[0]
        if len(found) > 1:
            raise RenameError(f"「{who}」對到不只一位，請改用編號（例如 {found[0]['id']}）")
    raise RenameError(f"這場沒有「{who}」；有的是：" + "、".join(meeting_speakers.display_name(sp) for sp in rows))


OLD_SESSION = "這場是舊版整理的，重新整理一次之後才能用"
INCOMPLETE_SESSION = "這場的整理檔不完整，重新整理一次之後才能用"
UNPROCESSED_SESSION = "這場還沒整理，整理完才能用"


def cannot_edit(folder):
    """這場不能照新版改的時候給的那一句：缺檔的（incomplete）講「整理檔不完整」，舊版整理的講「舊版整理的」。
    畫面上 speakers 的 reason 用同一句開頭。"""
    kind = session_kind(folder)
    return {"incomplete": INCOMPLETE_SESSION, "unprocessed": UNPROCESSED_SESSION}.get(kind, OLD_SESSION)
MDS = ("逐字稿.md", "重點.md", "會議記錄.md")


def session_kind(folder):
    """這一場整理到哪：
    processed＝有 notes.json 與 transcript.json（什麼都能改）；
    legacy＝有 transcript.json 與 md、沒有 notes.json（2026-11-21～22 之間整理的舊場次）：標題、名字、合併、改句子能改，
            重點與待辦照 md 原文帶著走（legacy_notes）；勾待辦、建議要先重新整理；
    unprocessed＝還沒整理（沒有 transcript.json、notes.json、md）：只能改標題（session.json）；
    incomplete＝其他缺檔的組合（例如 md 在、transcript.json 不見）：要先重新整理。"""
    folder = Path(folder)
    has = {name: (folder / name).is_file() for name in ("transcript.json", "notes.json") + MDS}
    if has["notes.json"]:   # 整理沒做完時補寫、只有「你記的」的 notes.json 不算整理過
        notes = read_json(folder / "notes.json")
        has["notes.json"] = not (isinstance(notes, dict) and notes.get("only_user_notes"))
    if has["transcript.json"] and has["notes.json"]:
        return "processed"
    if has["transcript.json"] and not has["notes.json"] and any(has[m] for m in MDS):
        return "legacy"
    if not any(has.values()):
        return "unprocessed"
    return "incomplete"


BREAK_LINE = re.compile(r"^\[(\d{2}):(\d{2}):(\d{2})\] （錄音(?:中斷|.*接著錄)")
STAMP_LINE = re.compile(r"^\[(\d{2}):(\d{2}):(\d{2})\] ")
SPAN = re.compile(r"(\d{2}):(\d{2}):(\d{2})–(\d{2}):(\d{2}):(\d{2})")


def _secs(h, m, s_):
    return int(h) * 3600 + int(m) * 60 + int(s_)


def legacy_notes(folder, speakers=None):
    """沒有 notes.json 的舊場次：從它自己的 重點.md、會議記錄.md 讀回概述、重點、待辦（照原文，不叫模型），
    重點與待辦前面的稱呼對回說話者編號（改名字之後跟著換）。只在記憶體裡用、不寫 notes.json。讀不懂就回錯。"""
    folder = Path(folder)
    try:
        highlights = (folder / "重點.md").read_text(encoding="utf-8") if (folder / "重點.md").is_file() else None
        minutes = (folder / "會議記錄.md").read_text(encoding="utf-8") if (folder / "會議記錄.md").is_file() else ""
        transcript_md = (folder / "逐字稿.md").read_text(encoding="utf-8") if (folder / "逐字稿.md").is_file() else ""
    except (OSError, UnicodeDecodeError):
        raise RenameError(cannot_edit(folder))
    by_display = {}
    for sp in (speakers or {}).get("speakers") or [] if isinstance(speakers, dict) else []:
        if isinstance(sp, dict) and isinstance(sp.get("id"), str):
            for key in {sp.get("label"), meeting_speakers.plain_label(sp.get("label")), meeting_speakers.display_name(sp) if sp.get("label") else None}:
                if isinstance(key, str) and key:
                    by_display.setdefault(key, sp["id"])

    def split_who(text):
        head, sep, rest = text.partition("：")
        if sep and head in by_display:
            return by_display[head], rest
        return None, text

    meta = session_meta(folder, 0)
    notes = {"legacy": True, "title": meta["title"], "when": meta["when"], "length": "", "ok": False, "overview": "",
             "sections": [], "actions": [], "failed_blocks": [], "breaks": [], "multi_source": False}
    for line in minutes.splitlines():
        if line.startswith("- 時間："):
            notes["when"] = line[len("- 時間："):].strip()
        elif line.startswith("- 長度："):
            notes["length"] = line[len("- 長度："):].strip()
    source = highlights if highlights is not None else minutes.split("\n## 逐字稿", 1)[0]
    lines = source.splitlines()
    if "## 這場在講什麼" in lines:
        notes["ok"] = True
        part, section = None, None
        overview = []
        for line in lines:
            if line.startswith("## "):
                part = line[3:].strip()
                section = None
                continue
            if part == "這場在講什麼":
                overview.append(line)
            elif part == "重點":
                if line.startswith("### "):
                    section = {"title": line[4:].strip(), "points": []}
                    notes["sections"].append(section)
                elif line.startswith("- ") and section is not None:
                    who, text = split_who(line[2:])
                    section["points"].append({"text": text, "speaker": who})
                elif line.startswith("有 ") and "沒有整理出重點" in line:
                    notes["failed_blocks"] = [{"start": _secs(*m[:3]), "end": _secs(*m[3:])} for m in SPAN.findall(line)]
            elif part == "要做的事" and line.startswith("- "):
                body, done = line[2:], None
                if body.startswith("[x] ") or body.startswith("[X] "):
                    body, done = body[4:], True
                elif body.startswith("[ ] "):
                    body = body[4:]
                who, text = split_who(body)
                notes["actions"].append({"text": text, "speaker": who, **({"done": True} if done else {})})
        notes["overview"] = "\n".join(overview).strip()
    # 逐字稿裡「錄音中斷…接著錄」那幾行照原文留著（舊場次沒有存缺口的秒數）
    notes["raw_breaks"] = [[_secs(*m.groups()[:3]), line] for line in transcript_md.split("\n\n")
                           for m in [BREAK_LINE.match(line.strip())] if m]
    return notes


def notes_or_legacy(folder, speakers=None):
    """整理過的場次回 notes.json；舊場次回 legacy_notes（記憶體裡的）；都不是就回錯。"""
    kind = session_kind(folder)
    if kind == "processed":
        notes = read_json(Path(folder) / "notes.json")
        if isinstance(notes, dict) and notes:
            return notes
    if kind == "legacy":
        return legacy_notes(folder, speakers if speakers is not None else read_json(Path(folder) / "speakers.json"))
    raise RenameError(cannot_edit(folder))


def render_with(folder, notes, transcript=None, speakers=None):
    """用給的 notes（可以是舊場次的 legacy_notes）重寫三份 md；notes 是舊場次的就不寫 notes.json。"""
    folder = Path(folder)
    transcript = transcript if transcript is not None else read_json(folder / "transcript.json")
    if not isinstance(transcript, dict) or not transcript:
        raise RenameError(cannot_edit(folder))
    speakers = speakers if speakers is not None else read_json(folder / "speakers.json")
    if notes.get("legacy"):
        notes = {**notes, "title": transcript.get("title") or notes["title"]}
    return render_documents(folder, notes["title"], notes["when"], notes["length"], transcript.get("paragraphs") or [], notes, speakers)


def rerender(folder):
    """只重寫三份 md（用存好的 transcript.json、notes.json、speakers.json），不跑辨識也不叫模型。舊場次（沒有 notes.json）照 md 原文帶著重點與待辦。"""
    return render_with(folder, notes_or_legacy(folder))


def speaker_voice(folder, sp):
    """這位在這一場的聲音特徵（幾群合併），沒有就 (None, 0, None)。"""
    import meeting_voices
    if sp.get("is_me") and not sp.get("clusters"):
        return None, 0.0, None
    path = Path(folder) / "diarization" / f"{sp['track']}.voices.json"
    voices = meeting_voices.read_session_voices(path)
    rows = [voices[c] for c in sp.get("clusters") or [] if c in voices]
    if not rows:
        return None, 0.0, None
    vector, seconds = meeting_voices.combine([(r["vector"], r["seconds"]) for r in rows])
    pitch = max(rows, key=lambda r: r["seconds"]).get("pitch_hz")
    return vector, seconds, pitch


def rename_speaker(folder, who, name=None, remember=False, data_dir=None, my_name=None):
    """把某一場的某位說話人改成 name（None＝拿掉名字，回到「說話人 N」）。remember=True 另外記住這個人的聲音。
    先確認這場可以重寫記錄，才動任何檔（舊版場次直接回錯，不會先改 speakers.json 或先存聲音）。
    對「我」按記住：存成「我」那一筆（不另外多一個人）。改名後再記住：更新同一筆，不新增。
    改完重寫三份 md。回傳 {"speaker","name","remembered"}。"""
    import meeting_voices
    folder = Path(folder)
    speakers = read_json(folder / "speakers.json")
    if not isinstance(speakers, dict) or speakers.get("status") != "ok":
        raise RenameError("這場沒有分出說話者，沒有可以改的名字")
    transcript = read_json(folder / "transcript.json")
    if not isinstance(transcript, dict) or not transcript:
        raise RenameError(cannot_edit(folder))
    notes = notes_or_legacy(folder, speakers)   # 舊場次：改名字之前先把 md 裡的重點與待辦對回說話者
    sp = find_speaker(speakers, who)
    name = (name or "").strip() or None
    if name and len(name) > 40:
        raise RenameError("名字太長了（最多 40 個字）")
    for other in speakers["speakers"]:  # 一個名字只掛一個人：撞名不默默拿掉別人的名字，請明確合併
        if other is not sp and name and (other.get("name") or "").strip().casefold() == name.casefold() and other.get("name_source") in ("my_name", "remembered", "user"):
            raise RenameError(f"「{name}」已經是這場另一位（{meeting_speakers.display_name(other)}）的名字；如果是同一個人，請用「合併」")
    remembered = False
    if remember:
        if not name:
            raise RenameError("要記住這個人，請給一個名字")
        if data_dir is None:
            raise RenameError("要記住聲音需要資料目錄")
        vector, seconds, pitch = speaker_voice(folder, sp)
        if vector is None:
            raise RenameError("這位沒有存下聲音特徵（線上會議的麥克風、或這場是舊版整理的），只改名字、沒有記住聲音")
        try:
            meeting_voices.remember(data_dir, name, vector, seconds, source=folder.name, pitch_hz=pitch,
                                    me=bool(sp.get("is_me")), person_id=sp.get("person"))
        except meeting_voices.PeopleFileError as exc:
            raise RenameError(f"聲音沒有記住：{exc}；這次什麼都沒改")
        except OSError as exc:
            raise RenameError(f"聲音沒有記住（記住的人的檔案寫不進去：{type(exc).__name__}）；這次什麼都沒改")
        except ValueError as exc:
            raise RenameError(f"聲音沒有記住：{exc}；這次什麼都沒改")
        remembered = True
    sp.pop("name_evidence", None)
    if name:
        sp.update(name=name, name_source="user")
    elif sp.get("is_me") and my_name:
        sp.update(name=my_name, name_source="my_name")
    else:
        sp.update(name=None, name_source=None)
    write_json(folder / "speakers.json", speakers)
    render_with(folder, notes, transcript, speakers)
    return {"speaker": sp["id"], "name": name, "remembered": remembered}


def human_length(seconds):
    seconds = int(round(seconds))
    h, m = seconds // 3600, seconds % 3600 // 60
    if h:
        return f"{h} 小時 {m} 分"
    return f"{m} 分 {seconds % 60} 秒" if m < 5 else f"{m} 分"


TITLE_FILE = "title.json"


class TitleFileError(ValueError):
    """title.json 在、但不能用（是資料夾、讀不到、不是完整的 JSON、欄位型別不對）：不能當成空的，免得使用者取的標題被蓋掉。"""

    def __init__(self, why):
        super().__init__(f"這場的「{TITLE_FILE}」{why}")
        self.file = TITLE_FILE


def title_record_problem(folder):
    """title.json 有什麼問題（沒問題或不存在回 None）：一句話。"""
    path = Path(folder) / TITLE_FILE
    if not path.exists() and not path.is_symlink():
        return None
    if not path.is_file():
        return "是一個資料夾（或不是一般的檔案）"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError) as exc:
        return f"讀不到（{type(exc).__name__}）"
    except ValueError:
        return "壞了（不是完整的 JSON）"
    if not isinstance(data, dict) or any(data.get(k) is not None and not isinstance(data.get(k), str) for k in ("user", "auto")):
        return "壞了（內容不對）"
    return None


def read_title_record(folder):
    """引擎自己記的「標題是誰取的」：{"user": 使用者取的或 None, "auto": 整理時自動取的或 None}；還沒有這個檔回 None。
    不靠 session.json（App 的「接著錄」會重寫它、不帶 title_source）。檔案在但不能用丟 TitleFileError（不默默當成空的）。"""
    problem = title_record_problem(folder)
    if problem:
        raise TitleFileError(problem)
    data = read_json(Path(folder) / TITLE_FILE)
    if not isinstance(data, dict):
        return None
    pick = lambda k: data[k].strip() if isinstance(data.get(k), str) and data[k].strip() else None
    return {"user": pick("user"), "auto": pick("auto")}


def write_title_record(folder, user=None, auto=None):
    write_json(Path(folder) / TITLE_FILE, {"version": 1, "user": user, "auto": auto})


def default_title(folder, info=None):
    info = info if isinstance(info, dict) else (read_json(Path(folder) / "session.json", {}) or {})
    info = info if isinstance(info, dict) else {}
    stamp = (info.get("started_local") or "")[:16] or datetime.fromtimestamp(Path(folder).stat().st_mtime).strftime("%Y-%m-%d %H:%M")
    return f"會議記錄 {stamp}"


def user_title(folder, info=None):
    """使用者取的標題（沒有就空字串）。有 title.json 就只看它；沒有（舊場次、還沒整理過）才看 session.json：
    錄音時就有的標題、或舊版 set-title 存的算使用者的；標了 auto／default 的、或跟 notes.json 記的自動標題一樣的不算。"""
    folder = Path(folder)
    record = read_title_record(folder)
    if record is not None:
        return record["user"] or ""
    info = info if isinstance(info, dict) else (read_json(folder / "session.json", {}) or {})
    info = info if isinstance(info, dict) else {}
    title = (info.get("title") or "").strip() if isinstance(info.get("title"), str) else ""
    if not title or info.get("title_source") in ("auto", "default"):
        return ""
    notes = read_json(folder / "notes.json")
    if isinstance(notes, dict) and notes.get("title_source") == "auto" and notes.get("title") == title:
        return ""
    return title


def session_meta(folder, duration):
    info = read_json(Path(folder) / "session.json", {}) or {}
    info = info if isinstance(info, dict) else {}
    started = info.get("started_local")
    # 使用者取的標題一律照用；整理時自動取的重新整理時重取
    title = user_title(folder, info)
    source = "user" if title else "default"
    if not title:
        title = default_title(folder, info)
    ended = info.get("ended_local")
    when = (started or "")[:16]
    if when and ended:
        when += f"–{ended[11:16]}"
    return {"title": title, "title_source": source, "when": when or "（未記錄）", "info": info}


# ---------------------------------------------------------------- 主流程

def read_terms(folder):
    """資料夾裡的 terms.txt（一行一個詞）；沒有就空。"""
    try:
        lines = (Path(folder) / "terms.txt").read_text(encoding="utf-8").splitlines()
    except OSError:
        return []
    out = []
    for line in lines:
        term = line.strip().lstrip("-•").strip()
        if term and not term.startswith("#") and term not in out and len(term) <= 40:
            out.append(term)
    return out


def run_speakers(folder, all_segs, sources, offsets, tracks, diarize, progress, voices=None, removed=None):
    """分人並把結果寫成 speakers.json；任何錯誤都變成「沒有分人」加一句原因，不往外丟。
    removed：錄音清掉的那幾條 {名稱: 秒數}（0.9.17）：沒有錄音可以重分，只沿用上次分人的結果（meeting_speakers.diarize_track）。
    sources 裡有遮掉提示音的（0.9.18，meeting_system_audio.MaskedSource）：那一條分人時也聽不到那幾段。"""
    folder = Path(folder)
    try:
        wavs = {tr["name"]: (tr["wav"], sources[tr["name"]].seconds) for tr in tracks if tr["name"] in sources}
        for name, seconds in (removed or {}).items():
            wavs.setdefault(name, (None, seconds))
        masks = {name: src.spans for name, src in sources.items() if getattr(src, "spans", None)}
        info = meeting_speakers.label_speakers(folder, all_segs, wavs, offsets, diarize, progress=progress, voices=voices,
                                               **({"masks": masks} if masks else {}))
    except Exception as exc:  # 保險：分人的程式本身出錯也不能拖垮整理
        for s in all_segs:
            s.pop("speaker", None)
        info = {"version": meeting_speakers.DATA_VERSION, "status": "failed", "reason": meeting_speakers.reason_text("failed"),
                "error": f"{type(exc).__name__}: {exc}"[:300], "speakers": [], "sentences": [],
                "names": {"timeline": None, "assignment": None}, "echo": {"checked": False, "duplicates": []}}
    timeline = folder / "speaker-timeline.jsonl"
    if timeline.is_file():
        starts = [timeline_start_ns(tr["timeline"]) for tr in tracks]
        known = [v for v in starts if v is not None]
        parsed = meeting_speakers.load_speaker_timeline(timeline, base_ns=min(known) if known else None)
        # 名字不寫進 speakers.json：只記有沒有、幾段，之後對名字時再讀原檔
        info["names"] = {"timeline": timeline.name, "base_ns": min(known) if known else None, "apps": parsed["apps"],
                         "speaking_intervals": len(parsed["intervals"]), "assignment": None}
    try:
        write_json(folder / "speakers.json", info)
    except OSError as exc:
        progress(f"[分人] speakers.json 寫不進去：{type(exc).__name__}")
    status = info["status"]
    progress(f"[分人] {status}，{len(info.get('speakers') or [])} 位" + ("" if status == "ok" else f"：{info.get('reason')}"))
    return info


def live_reuse_for(folder, models, model_sig, process):
    """有會議中辨識留下的 live/asr 才考慮重用；沒開（這一批預設關）就只記一句「沒開」。沒有 live/ 的場次什麼都不加。"""
    import meeting_asr
    if not (Path(folder) / "live" / "asr").is_dir():
        return None
    if not meeting_asr.reuse_enabled():
        process["live_reuse"] = {"enabled": False}
        return None
    try:
        if model_sig is None:
            if models is None:
                raise RuntimeError("沒有辨識模型的身分")
            path = os.environ.get("OWNVOICE_MEETING_ASR_PATH") or models.engine.registry.local_path("ownvoice.asr")
            model_sig = meeting_asr.model_signature(path)
        return meeting_asr.LiveReuse(folder, model_sig)
    except Exception as exc:   # 算不出模型身分：不重用，照常從頭辨識
        process["live_reuse"] = {"enabled": False, "error": type(exc).__name__}
        return None


def new_process(folder):
    return {"folder": str(folder), "started": datetime.now().isoformat(timespec="seconds"), "state": "running", "pid": os.getpid(),
            "steps": {}, "tracks": {},
            "chunks": {"recognized": 0, "cached": 0, "silent": 0, "failed": 0, "dropped_segments": 0},
            "failed_chunks": [], "repeats": [], "summary": {"blocks": 0, "cached": 0, "failed": [], "dropped_points": [], "notes": []},
            "models": {}, "peak_rss_mb": 0, "done": False}


def begin_run(folder, log_offset=None):
    """會後整理一拿到鎖就呼叫（做任何步驟之前）：process.json 換成這一輪的（開始時間、步驟清空、state="running"、done=false），
    畫面不會再讀到上一輪的「四步都完成」。log_offset：這一輪的紀錄從 process.log 的第幾個位元組開始（不知道就 None）。"""
    folder = Path(folder)
    old = read_json(folder / "process.json", {}) or {}
    old = old if isinstance(old, dict) else {}
    process = new_process(folder)
    process["previous_runs"] = (old.get("previous_runs") or 0) + (1 if old else 0)
    process["log_offset"] = log_offset
    carry_removed_audio(old, process)
    write_json(folder / "process.json", process)
    return process


def carry_removed_audio(old, process):
    """電腦聲音那條的錄音已經清掉的紀錄（process.json 的 system_audio，removed 為真）帶到這一輪：錄音不會回來，畫面一直講得清楚。
    其他場次（沒有這一筆、或 removed 是 false）什麼都不加。
    0.9.18：清掉之前那一輪遮掉的提示音（system_sounds，skipped 大於 0）也帶過來：那一條的句子照辨識暫存沿用，遮掉的照樣沒有。"""
    record = old.get("system_audio") if isinstance(old, dict) else None
    if isinstance(record, dict) and record.get("removed") is True:
        process["system_audio"] = record
        sounds = old.get(SOUNDS_FIELD)
        if isinstance(sounds, dict) and isinstance(sounds.get("skipped"), int) and sounds["skipped"] > 0:
            process[SOUNDS_FIELD] = sounds


SOUNDS_FIELD = "system_sounds"
SYSTEM_TRACK = "system"
SOUNDS_GONE = "電腦聲音那條的錄音已經清掉，沒有聲音可以比對提示音；那一條沿用原本聽出來的句子"


def mask_repeated_sounds(src, true_time=None):
    """電腦聲音那條：同一場重複出現、位元相同、不超過 5 秒的提示音在辨識前當成靜音（0.9.18，meeting_system_audio.repeated_sounds）。
    回傳 (要拿去辨識的來源, process.json 的 system_sounds)。沒有符合就原樣回來源、紀錄是固定的 {"skipped": 0}；
    比對本身出錯就照平常辨識（不遮）、紀錄多一句 why。"""
    import meeting_system_audio
    try:
        spans = meeting_system_audio.repeated_sounds(src)
    except Exception as exc:
        return src, {"skipped": 0, "why": f"讀不了電腦聲音那條錄音來比對提示音（{type(exc).__name__}），照平常辨識"}
    record = meeting_system_audio.sounds_record(spans, true_time)
    return (meeting_system_audio.MaskedSource(src, spans) if spans else src), record


# ---------------------------------------------------------------- 失敗的原因（2026-11-23）
#
# 整理失敗時寫進 process.json 的 failure：{"reason": 分類, "text": 給人看的一句話}。只有判斷得出來才給明確的分類，其餘一律 unknown。

class NoAudioError(FileNotFoundError):
    """錄音檔不在、讀不開或是空的。"""


class ModelMissingError(FileNotFoundError):
    """整理要用的本機模型不在（還沒下載或被搬走）。"""


FAILURE_TEXT = {"no_audio": "錄音檔是空的或讀不開，沒辦法整理",
                "disk_full": "電腦的磁碟空間不夠，整理寫不進去；清出空間後再按「重新整理一次」",
                "memory": "電腦的記憶體不夠，整理被中斷；關掉一些程式後再按「重新整理一次」",
                "model_missing": "整理要用的本機模型不在，請到原聲設定重新準備模型",
                "bad_file": "這場有一個檔壞了或是資料夾，整理寫不進去；把它移走後再按「重新整理一次」",
                "unknown": "整理沒有完成，原因不確定"}
METAL_OOM = ("kIOGPUCommandBufferCallbackErrorOutOfMemory", "Insufficient Memory")


def classify_failure(exc):
    """例外 → {"reason", "text"}。只認得出這幾種：錄音檔、磁碟滿、記憶體不夠、模型不在；其他都是 unknown（不猜）。"""
    import errno
    reason = "unknown"
    if isinstance(exc, TitleFileError):
        return {"reason": "bad_file", "file": exc.file, "at": round(time.time(), 1),
                "text": f"{exc}，整理寫不進去；把它移走後再按「重新整理一次」"}
    if isinstance(exc, NoAudioError):
        reason = "no_audio"
    elif isinstance(exc, ModelMissingError):
        reason = "model_missing"
    elif isinstance(exc, MemoryError) or (isinstance(exc, RuntimeError) and any(m in str(exc) for m in METAL_OOM)):
        reason = "memory"
    elif isinstance(exc, OSError) and exc.errno in (errno.ENOSPC, errno.EDQUOT):
        reason = "disk_full"
    out = {"reason": reason, "text": FAILURE_TEXT[reason], "at": round(time.time(), 1)}
    if reason == "unknown":
        out["detail"] = type(exc).__name__
    return out


def record_failure(folder, exc):
    """整理行程在 process_session 之外失敗（載入模型、認人準備）時，把原因補進這一輪的 process.json。寫不進去就算了。"""
    path = Path(folder) / "process.json"
    process = read_json(path, {}) or {}
    if not isinstance(process, dict) or process.get("failure"):
        return
    process.update(state="failed", done=False, failure=classify_failure(exc))
    try:
        write_json(path, process)
    except OSError:
        pass


def _drop_undo(folder, data_dir=None):
    """清掉這一場的退回快照，連同它們存在資料目錄 voiceprints/undo/ 的那幾份（只刪這場的檔名，不碰別場）。"""
    folder = Path(folder)
    undo_dir = folder / "diarization" / "undo"
    names = set()
    for path in sorted(undo_dir.glob("*.json")) if undo_dir.is_dir() else []:
        record = read_json(path)
        name = record.get("voices") if isinstance(record, dict) else None
        if isinstance(name, str) and name.startswith(folder.name + "-") and "/" not in name and ".." not in name:
            names.add(name)
    roots = {Path(data_dir).expanduser()} if data_dir else set()
    roots.add(folder.parent.parent)   # <資料目錄>/meetings/<場次>
    for root in roots:
        for name in names:
            (root / "voiceprints" / "undo" / name).unlink(missing_ok=True)
    shutil.rmtree(undo_dir, ignore_errors=True)


# 「看起來像一個人講」的提示（2026-11-25 急件第三版）。只是資訊：引擎不會據此改整理方式（種類只看明講的 kind），
# 畫面之後拿它在會後記錄頁問「這一場好像只有你在講，要不要改成一個人講」，由使用者按。
# 驗收實測：同樣是電腦聲音「1 段、約 9 秒」，真話與雜訊在數字門檻上分不出來，所以這個判斷不拿來自動改種類。
# 電腦聲音那條的門檻，依 11/24 試講（92 分鐘、一個人講）與合成資料定：
# - 那場的電腦聲音整條只有 6.6 秒有聲音（錄音核心量的 secondsWithSound），辨識器卻在靜音裡編出 1 段、約 30 秒的字；
#   另一次重跑辨識出 2 段以上，但分人工具（有自己的語音偵測）說那條沒有人在講。
# - 線上會議對方只講幾句話：辨識有 2 段以上、5 秒以上，分人工具也聽得到說話，走 meeting_speakers 的線上模式，對方會被分成說話者。
# 所以：線上模式（電腦聲音分出了人）一律算對方在場；只分麥克風時，電腦聲音那條只要辨識出任何字、
# 而且錄音核心量到 SYSTEM_SOUND_MIN_S 秒以上的聲音（或量不到），就當成至少一位對方（拿不準）。
# 只有「沒辨識出字」或「聲音少於門檻、而且（辨識不到 5 秒或不到 2 段，或分人工具說沒人在講）」才算雜訊。
SYSTEM_SOUND_MIN_S = 10.0


def system_sound_seconds(info):
    """session.json 裡錄音核心量的電腦聲音有聲秒數（接著錄的各段加起來）；量不到回 None。"""
    total, seen = 0.0, False
    for part in [info or {}] + [p for p in ((info or {}).get("previous_parts") or []) if isinstance(p, dict)]:
        value = ((part.get("tracks") or {}).get("system") or {}).get("secondsWithSound")
        if isinstance(value, (int, float)) and value >= 0:
            total, seen = total + float(value), True
    return round(total, 1) if seen else None


def judge_people(speakers, segments, info=None):
    """這一場數到幾個人、看起來像不像一個人講（只是提示）。回傳寫進 process.json 的 people：
    {looks_like_talk, count, mic, system（none／noise／speech／diarized）, system_asr_seconds, system_segments, system_sound_seconds, why}。"""
    import meeting_speakers
    sp = speakers or {}
    out = {"looks_like_talk": False, "count": None, "mic": None, "system": None}
    sys_segs = [x for x in segments or [] if x.get("source") == "system" and not x.get("failed")]
    asr_s = round(sum(max(0.0, x["end"] - x["start"]) for x in sys_segs), 1)
    sound = system_sound_seconds(info)
    out.update(system_asr_seconds=asr_s, system_segments=len(sys_segs), system_sound_seconds=sound)
    if sp.get("status") != "ok":
        out["why"] = f"speakers_{sp.get('status') or 'none'}"   # 分人沒跑完（工具不在、失敗、略過）：不判成一個人講
        return out
    rows = sp.get("speakers") or []
    tracks = sp.get("tracks") or {}
    if sp.get("mode") != "single_mic":
        out.update(count=len(rows), mic=sum(1 for r in rows if r.get("track") != "system"), system="diarized", why="online")
        return out
    mic_rows = [r for r in rows if r.get("track") != "system"]
    out["mic"] = len(mic_rows)
    if (tracks.get("mic") or {}).get("status") != "ok":
        out["why"] = "mic_not_diarized"
        return out
    if not sys_segs:
        out["system"] = "none"
    else:
        thin = asr_s < meeting_speakers.SPEECH_MIN_SECONDS or len(sys_segs) < meeting_speakers.SPEECH_MIN_SEGMENTS or \
            sp.get("fallback") == "system_no_speech" or (tracks.get("system") or {}).get("status") == "no_speech"
        out["system"] = "noise" if thin and sound is not None and sound < SYSTEM_SOUND_MIN_S else "speech"
    out["count"] = len(mic_rows) + (1 if out["system"] == "speech" else 0)
    out["looks_like_talk"] = out["count"] == 1
    out["why"] = "one_mic_speaker" if out["looks_like_talk"] else ("system_has_speech" if out["system"] == "speech" else "mic_speakers")
    return out


def block_swallowed(res):
    """這一塊整理時有哪一步出錯但被吞掉（照樣算 ok）：action（問待辦）、attr（標說話人）。"""
    out = []
    if res.get("action_error"):
        out.append("action")
    if any(a.get("how") == "attr_error" for a in res.get("attribution") or []):
        out.append("attr")
    return out


DEGRADED_STEPS = {"action": "整理待辦", "attr": "標說話人", "group": "分組小標", "overview": "寫概述"}


def summary_degraded(summary):
    """process.json 的 summary 裡，哪幾步出錯而改用了保底做法（回傳 DEGRADED_STEPS 的鍵）。
    分組出錯或格式不對 → 照時間切小節；概述出錯或對不上 → 小標組成的保底句；待辦、標人出錯 → 那一塊少了待辦或說話人。"""
    summary = summary if isinstance(summary, dict) else {}
    out = set()
    for row in summary.get("swallowed") or []:
        out.update(row.get("steps") or [])
    for note in summary.get("notes") or []:
        if not isinstance(note, str):
            continue
        if note.startswith("group ") and (" error " in note or "bad_format" in note):
            out.add("group")
        elif note.startswith("overview_"):
            out.add("overview")
    return out


def summarize_paragraphs(folder, paragraphs, all_segs, speakers, has_speakers, speaker_label, kind, gen, convert, process, progress,
                         keep=None):
    """重點整理那一段（會後整理與只重整重點共用）：分塊 → 每塊照快取鑰匙沿用或重新整理 → 掛說話人 → 分組 → 概述。
    回傳 (ok, overview, sections, failed_blocks, action_rows)；process 的 summary 欄位就地記下塊數、快取命中、丟掉的點。
    keep（dict）：把塊、每塊的結果、分好組的重點（每一點帶 _block）、每條待辦來自第幾塊留給下一步（meeting_outline）用。"""
    ok, overview, sections, failed_blocks = False, "", [], []
    action_rows, action_blocks = [], []
    blocks = split_blocks(paragraphs, label_of=speaker_label if has_speakers else None)
    process["summary"]["blocks"] = len(blocks)
    process["summary"]["prompt_version"] = PROMPT_VERSION
    block_results = []
    for b in blocks:
        # 有說話人的塊：整理的提示跟不分人一樣，但標示跟著分人結果變，所以快取鍵把每行的說話人也算進去
        basis = (CITE_VERSION + json.dumps(b["lines"], ensure_ascii=False)) if b.get("lines") else b["text"]
        key = hashlib.sha1((PROMPT_VERSION + (kind if kind != "talk" else "talk-" + TALK_PROMPT_VERSION) + basis).encode()).hexdigest()[:16]
        path = folder / "summary" / f"block-{b['index']:04d}.json"
        # 每塊多留一格「上一份」（other-NNNN.json）：換種類（會議↔一個人講）再換回來、或改字後復原，不用整場重做；
        # 一塊最多兩份，資料夾不會一直長大
        other = folder / "summary" / f"other-{b['index']:04d}.json"
        cached = read_json(path)
        spare = read_json(other) if other.is_file() else None
        hit = lambda c: isinstance(c, dict) and c.get("key") == key and c.get("status") == "ok"
        if hit(cached):
            process["summary"]["cached"] += 1
            res = cached
        elif hit(spare):
            process["summary"]["cached"] += 1
            res = spare
            if isinstance(cached, dict) and cached.get("status") == "ok":
                write_json(other, cached)   # 兩份對調：剛才那份留在備用格
            else:
                other.unlink(missing_ok=True)
            write_json(path, spare)
        else:
            res = summarize_block(b, gen, convert=convert, want_actions=(kind != "talk"), kind=kind)
            res["key"] = key
            swallowed = block_swallowed(res)
            if res["status"] == "ok" and not swallowed:   # 待辦或標人那一步出錯的塊不進快取，下次重試
                if isinstance(cached, dict) and cached.get("status") == "ok":
                    write_json(other, cached)
                write_json(path, res)
            if swallowed:
                process["summary"].setdefault("swallowed", []).append({"block": b["index"], "steps": swallowed})
        block_results.append(res)
        for d in res.get("dropped", []):
            process["summary"]["dropped_points"].append({"block": b["index"], **d})
        if res["status"] != "ok":
            process["summary"]["failed"].append({"block": b["index"], "status": res["status"], "error": res.get("error")})
            failed_blocks.append(b)
        progress(f"[整理] 第 {b['index'] + 1}/{len(blocks)} 塊：{res['status']}，{len(res.get('points', []))} 點")
    # 標人那一步回的是「說話人 1」這種編號標示；存成說話人編號，顯示時再換成名字
    by_label = {v: k for k, v in ((speakers or {}).get("labels") or {}).items()} if has_speakers else {}
    points, attribution = [], {"points": 0, "points_labeled": 0, "actions": 0, "actions_labeled": 0, "stripped_prefix": 0, "why": {}}
    for r in block_results:
        who, srcs = r.get("point_speakers") or [], r.get("point_src") or []
        for i, p in enumerate(r.get("points", [])):
            label = who[i] if i < len(who) else None
            points.append({"text": p, "start": r["start"], "speaker": by_label.get(label) if label else None, "_block": r["index"],
                           **({"src": srcs[i]} if label and i < len(srcs) and srcs[i] else {})})
        who, srcs = r.get("action_speakers") or [], r.get("action_src") or []
        for i, a in enumerate(r.get("actions", [])):
            label = who[i] if i < len(who) else None
            cited = srcs[i] if label and i < len(srcs) and srcs[i] else None
            at = action_start(a, all_segs, r["start"], r["end"], cited)
            row = {"text": a, "speaker": by_label.get(label) if label else None,
                   **({"start": at} if at is not None else {}), **({"src": cited} if cited else {})}
            if not any(x["text"] == row["text"] and x["speaker"] == row["speaker"] for x in action_rows):
                action_rows.append(row)
                action_blocks.append(r["index"])
        for row in r.get("attribution", []):
            kind_ = row["kind"] + "s"
            attribution[kind_] += 1
            attribution[kind_ + "_labeled"] += 1 if row["speaker"] else 0
            attribution["stripped_prefix"] += 1 if row.get("stripped_prefix") else 0
            attribution["why"][row["how"]] = attribution["why"].get(row["how"], 0) + 1
    if has_speakers:
        process["summary"]["speaker_attribution"] = attribution
    if points:
        # 分組與概述只看內容（不含說話人），說話人在最後才加到每一點前面
        sections, group_notes = group_points(points, gen, convert=convert)
        process["summary"]["notes"] += group_notes
        overview, note = make_overview(sections, gen, convert=convert, kind=kind)
        if note:
            process["summary"]["notes"].append(note)
        ok = True
    if keep is not None:
        keep.update(blocks=blocks, results=block_results, sections=sections, action_blocks=action_blocks)
    return ok, overview, sections, failed_blocks, action_rows


def process_session(folder, recognize=None, generate=None, models=None, progress=print, summarize=True, prompt="", guard=None, convert=None, kind=None, chunk_max_s=CHUNK_MAX_S, diarize=None,
                    fix_words=None, voices=None, infer_names=True, auto_title=None, live_model_sig=None, meeting_vocab=None, embed=None):
    """跑完整流程。kind="talk" 為演講模式（不產生「要做的事」）；預設讀 session.json 的 kind，再預設 meeting。recognize / generate 可注入（測試）；否則用 models（LocalModels）。重跑會接著做。
    diarize：分人用的函式（meeting_speakers.FluidAudioRunner 或測試的假函式）；None 就不分人、輸出跟以前一樣。
    fix_words：text → (text, 紀錄)，套個人字庫的固定替換與名稱寫法（meeting_words）；None 時用 models 的，沒有 models 就不套。
    voices：meeting_voices.Voices（靠聲音認人、我的名字）；None 就不認人。
    infer_names：分出說話人之後，用整理模型從對話推測名字（name_guess）；做不成就照舊。
    meeting_vocab：會議用詞與會議專用換字（meeting_vocab.MeetingVocab）；None 時用 models 的（資料目錄的 meeting-terms.json），沒有 models 就沒有。
    種類：kind 參數（指令的 --kind）優先，其次 session.json 的 kind，都沒有就是 meeting；引擎不會自己改成 talk（people 只是提示）。"""
    folder = Path(folder)
    process = new_process(folder)
    problem = title_record_problem(folder)   # 一開始就看：整理到最後一步才寫不進去，前面全白做
    if problem:
        exc = TitleFileError(problem)
        process.update(state="failed", failure=classify_failure(exc))
        progress(f"[失敗] {process['failure']['text']}")
        write_json(folder / "process.json", process)
        raise exc
    previous_notes = read_json(folder / "notes.json")   # 重新整理時帶過去：按過「不用」的建議、勾掉的待辦
    import meeting_review
    try:   # 使用者在畫面上改過的（合併、這一句不是他、名字、套用的寫法）先收起來，整理完照著做回去
        edits = meeting_review.stash_edits(folder)
    except (OSError, ValueError, TypeError, KeyError, AttributeError, IndexError) as exc:
        edits = []
        progress(f"[修改] 收不到這場改過的東西：{type(exc).__name__}")
    _drop_undo(folder, getattr(voices, "data_dir", None))   # 重新整理：在畫面上做過的動作的退回快照全部作廢
    try:   # 分人做到一半被砍留下的遮罩暫存檔（0.9.18）：這一輪一開始就清（呼叫的人拿著這一場的鎖）
        meeting_speakers.sweep_masked_temps(folder)
    except Exception:
        pass
    fold = None
    if (folder / "live" / "user.jsonl").is_file():   # 錄音中的使用者動作（沒有的舊場次完全不經過這裡）
        try:
            import meeting_live_fold
            fold = meeting_live_fold.start(folder, process, progress)
        except Exception as exc:
            process.setdefault("notes", []).append(f"錄音時記下的東西沒有收進來：{type(exc).__name__}")
        if fold is not None:   # 這一輪被中斷或失敗時，畫面照樣讀得到「你記的」（已經有完整的 notes.json 就不動）
            fold.guard("隨手記", fold.keep_for_failure)
    old = read_json(folder / "process.json", {}) or {}
    old = old if isinstance(old, dict) else {}
    if old.get("state") == "running" and old.get("pid") == os.getpid() and "previous_runs" in old:
        # begin_run 已經開好這一輪：沿用它的開始時間與紀錄位置
        process.update(started=old.get("started") or process["started"], previous_runs=old["previous_runs"], log_offset=old.get("log_offset"))
    else:
        process["previous_runs"] = (old.get("previous_runs") or 0) + (1 if old else 0)
    carry_removed_audio(old, process)

    def step(name, started):
        process["steps"][name] = round(process["steps"].get(name, 0) + now() - started, 2)
        process["peak_rss_mb"] = peak_rss_mb()
        write_json(folder / "process.json", process)

    try:
        tracks = find_tracks(folder)
        if not tracks:
            raise NoAudioError("資料夾裡沒有 .wav 錄音檔")
        track_gaps = {}
        for tr in tracks:
            if len(tr.get("parts") or []) > 1:
                try:
                    tr["wav"], gaps = join_parts(folder, tr, progress)
                except Exception as exc:  # 拼不起來就只用第一段，不讓整場失敗
                    progress(f"[{tr['name']}] 接著錄的幾段拼不起來，只用第一段：{type(exc).__name__}: {exc}")
                    process.setdefault("notes", []).append(f"{tr['name']} 接著錄的幾段拼不起來，只用第一段")
                    gaps = []
                process.setdefault("resume_gaps", {})[tr["name"]] = gaps
                track_gaps[tr["name"]] = gaps
                bad = [name for g in gaps for name in g.get("bad") or []]
                if bad:
                    process.setdefault("notes", []).append(f"{tr['name']} 有 {len(bad)} 段錄音檔讀不出來（{'、'.join(bad)}），當成中斷的缺口，前後照時間接起來")
                if any(g.get("seconds") is not None and g["seconds"] > g.get("filled", g["seconds"]) for g in gaps):
                    process.setdefault("notes", []).append(f"{tr['name']} 有中斷超過 {MAX_RESUME_GAP_S // 3600} 小時：錄音檔只補 {MAX_RESUME_GAP_S // 3600} 小時靜音，逐字稿的時間照實際時間")
        # 錄音清掉、但整理過的聲音（0.9.17）：時間軸還在，照樣拿來對齊（其他條的位移才跟以前一樣），句子從辨識暫存拿回來
        ghosts = removed_tracks(folder, {tr["name"] for tr in tracks})
        for g in ghosts:
            manifest = read_json(folder / "joined" / f"{g['name']}.json")
            gaps = manifest.get("gaps") if isinstance(manifest, dict) else None
            if isinstance(gaps, list) and gaps and all(isinstance(x, dict) and _num(x.get("at")) for x in gaps):
                process.setdefault("resume_gaps", {})[g["name"]] = gaps
                track_gaps[g["name"]] = gaps
        offsets = track_offsets(tracks + ghosts)   # 第一段壞掉時 join_parts 會換時間軸，所以拼完才算
        if fold is not None:
            fold.guard("時間", fold.bind, tracks + ghosts, offsets)
            fold.guard("隨手記", fold.keep_for_failure)   # 對好時間軸了：補寫的那份也帶上錄音第幾秒

        def true_time(name, t):
            """拼好那條的第 t 秒 → 整場的真正時間（加上這條的位移、補回超過上限沒補的中斷）。"""
            return t + offsets.get(name, 0.0) + hidden_seconds(track_gaps.get(name), t)

        breaks = merge_breaks([(g["at"] + offsets[name] + hidden_seconds(gaps, g["at"], before=True), g["seconds"], bool(g.get("bad")))
                               for name, gaps in track_gaps.items() for g in gaps])
        info = read_json(folder / "session.json", {}) or {}
        # 種類只看明講的：指令的 --kind（kind 參數）優先，其次 session.json 的 kind，都沒有就是會議
        kind = kind or (info.get("kind") if info.get("kind") in ("meeting", "talk") else None) or "meeting"
        process["kind"] = kind
        terms = read_terms(folder)
        process["session_terms"] = len(terms)
        sources, plans, floors = {}, {}, {}
        sounds = None
        t = now()
        for tr in tracks:
            try:
                src = WavSource(tr["wav"])
            except Exception as exc:
                process["tracks"][tr["name"]] = {"error": f"{type(exc).__name__}: {exc}"}
                progress(f"[{tr['name']}] 讀不開，略過：{exc}")
                continue
            if tr["name"] == SYSTEM_TRACK:   # 0.9.18：重複的提示音在切塊、辨識、分人之前就當成靜音（錄音檔不動）
                src, sounds = mask_repeated_sounds(src, lambda x, n=tr["name"]: true_time(n, x))
                if sounds.get("skipped"):
                    progress(f"[{tr['name']}] 有 {sounds['skipped']} 次相同的提示音（{sounds['kinds']} 種），不轉成文字")
            sources[tr["name"]] = src
            # 切塊與底噪一律照沒遮的聲音（跟 0.9.17 一模一樣，起訖不位移）；遮罩只用在交給辨識與分人的聲音
            power = energy_power(getattr(src, "base", src))
            plans[tr["name"]] = plan_chunks(power, src.seconds, max_s=chunk_max_s)
            if hasattr(src, "overlaps"):
                for c in plans[tr["name"]]:
                    hit = src.overlaps(c["start"], c["end"])
                    if hit:
                        c["masked"] = hit
            floors[tr["name"]] = noise_floor_db(power)
            process["tracks"][tr["name"]] = {"seconds": round(src.seconds, 1), "offset": round(offsets[tr["name"]], 2), "noise_floor_db": round(floors[tr["name"]], 1),
                                             "chunks": len(plans[tr["name"]]),
                                             "cuts": {k: sum(1 for c in plans[tr["name"]] if c["cut"] == k) for k in ("quiet", "hard", "end")}}
        if not sources or all(s.seconds < 0.1 for s in sources.values()):
            raise NoAudioError("錄音檔都讀不開" if not sources else "錄音檔是空的")
        ghost_rows, ghost_seconds = {}, {}
        for g in ghosts:
            rows, seconds, came_from = removed_track_rows(folder, g["name"], offsets[g["name"]])
            known = (process.get("system_audio") or {}).get("track_seconds") if g["name"] == "system" else None
            if _num(known) and float(known) > seconds:
                seconds = float(known)   # 清掉時記下的這一條原本多長：比最後一句的結尾準
            ghost_rows[g["name"]], ghost_seconds[g["name"]] = rows, seconds
            process["tracks"][g["name"]] = {"seconds": round(seconds, 1), "offset": round(offsets[g["name"]], 2), "chunks": len(rows),
                                            "audio_removed": True, "sentences_from": came_from}
            progress(f"[{g['name']}] 錄音已經清掉：沿用已經聽出來的句子（{len(rows)} 塊，來自{'辨識暫存' if came_from == 'chunks' else '上一輪的逐字稿'}）")
        if SYSTEM_TRACK in ghost_rows:
            carried = process.get(SOUNDS_FIELD)
            if not (isinstance(carried, dict) and isinstance(carried.get("skipped"), int) and carried["skipped"] > 0):
                process[SOUNDS_FIELD] = {"skipped": 0, "why": SOUNDS_GONE}
        else:
            process[SOUNDS_FIELD] = sounds or {"skipped": 0}
        step("plan", t)
        duration = max([true_time(n, s.seconds) for n, s in sources.items()] + [true_time(n, s) for n, s in ghost_seconds.items()] or [0])
        meta = session_meta(folder, duration)

        # --- 會議用詞與會議專用換字（資料目錄的 meeting-terms.json；口述不讀）。讀不到就照沒有
        if meeting_vocab is None and models is not None and hasattr(models, "meeting_vocab"):
            try:
                meeting_vocab = models.meeting_vocab()
            except Exception as exc:
                process.setdefault("notes", []).append(f"會議用詞沒有載入：{type(exc).__name__}")
                meeting_vocab = None
        if meeting_vocab is not None and (meeting_vocab or meeting_vocab.problems):
            file_problems = [x for x in meeting_vocab.problems if x not in ("term", "replacement")]
            process["meeting_terms"] = {"terms": len(meeting_vocab.terms), "replacements": len(meeting_vocab.replacements),
                                        "skipped": len(meeting_vocab.problems) - len(file_problems),
                                        **({"problem": "會議用詞檔讀不了，這次當成沒有：" + "、".join(file_problems)} if file_problems else {})}

        # --- 辨識（需要時才載模型）
        t = now()
        results, failed = {}, []
        if recognize is None and models is not None:
            needed = any(load_done_chunk(folder, n, c) is None for n, plan in plans.items() for c in plan)
            if needed:
                if hasattr(models, "check_asr"):
                    models.check_asr()
                recognize = models.recognize
                if hasattr(models, "set_terms"):
                    models.set_terms(terms)
                prompt = models.asr_prompt()
                process["models"]["asr"] = models.asr_name()
                if meeting_vocab is not None and meeting_vocab.terms:
                    import meeting_asr
                    process["meeting_terms"].update(meeting_asr.prompt_fit(prompt, meeting_vocab.terms))
        recognize = recognize or (lambda audio: (_ for _ in ()).throw(RuntimeError("沒有辨識函式")))
        reuse = live_reuse_for(folder, models, live_model_sig, process)
        for name, plan in plans.items():
            results[name], bad = recognize_track(sources[name], name, plan, recognize, folder, prompt=prompt, guard=guard, progress=progress, process=process, convert=convert, floor_db=floors[name],
                                                 reuse=reuse)
            failed += bad
        if ghost_rows:   # 錄音清掉的那幾條：照辨識暫存，跟有錄音時重用暫存一樣（不載模型、不重聽）
            for name, rows in ghost_rows.items():
                results[name] = rows
                process["chunks"]["cached"] += len(rows)
            results = {n: results[n] for n in sorted(results)}
        if reuse is not None:
            process["live_reuse"] = {"enabled": True, **reuse.stats}
        process["failed_chunks"] = failed
        modes = {"prompt": 0, "no_prompt": 0, "no_prompt_trimmed": 0, "skipped_both": 0, "silent": 0}
        process["skipped_chunks"] = []
        for name, chunks in results.items():
            for c in chunks:
                key = "silent" if c.get("skipped") == "silent" else (c.get("mode") or "prompt")
                modes[key] = modes.get(key, 0) + 1
                if key == "skipped_both":
                    process["skipped_chunks"].append({"track": name, "index": c["index"], "start": c["start"], "end": c["end"], "fallback": c.get("fallback")})
        process["recognition"] = {"with_prompt_ok": modes["prompt"], "fell_back_no_prompt": modes["no_prompt"] + modes["no_prompt_trimmed"], "trimmed_repeat": modes["no_prompt_trimmed"],
                                  "skipped_both": modes["skipped_both"], "silent_skipped": modes["silent"], "failed": len(failed)}
        step("asr", t)
        if models is not None:
            models.unload_asr()

        # --- 逐字稿
        t = now()
        all_segs = []
        for name in results:
            segs = merge_chunks(results[name])
            for bad in [f for f in failed if f["track"] == name]:
                a, b = (bad[k] + hidden_seconds(track_gaps.get(name), bad[k]) for k in ("start", "end"))
                segs.append({"start": bad["start"], "end": bad["end"], "text": f"（這段 {clock(a)}–{clock(b)} 辨識失敗，錄音檔仍保留，重跑同一個指令可再試）", "failed": True})
            for s in segs:
                all_segs.append({**s, "source": name, "start": round(s["start"] + offsets[name], 2), "end": round(s["end"] + offsets[name], 2)})
        all_segs.sort(key=lambda s: (s["start"], s["end"]))
        for seg in all_segs:
            if not seg.get("failed"):
                seg["text"], found = collapse_repeats(seg["text"])
                if found:
                    process["repeats"].append({"where": "merged_segment", "start": seg["start"], "found": found})
        # 會議專用換字：辨識之後、其他步驟之前，把換字表上明確聽錯的字串換回來（只做一模一樣的字串取代）。
        # 換過的句子把原本聽到的留在 heard（畫面切換來看與復原用）；時間不動，「點一句聽原聲」照舊。
        word_ops = [op for op in edits if isinstance(op, dict) and op.get("op") in ("replace", "edit_line")]
        people_ops = [op for op in edits if op not in word_ops]
        if meeting_vocab is not None and meeting_vocab.replacements:
            import meeting_edits
            protect = meeting_edits.protected_learned(word_ops, meeting_vocab) if word_ops else {}
            counts, changed = {}, 0
            for seg in all_segs:
                if seg.get("failed"):
                    continue
                guard = protect.get((round(float(seg["start"]), 2), round(float(seg["end"]), 2), seg.get("source"))) if protect else None
                out, hits = meeting_edits.apply_vocab_protected(meeting_vocab, seg["text"], guard) if guard else meeting_vocab.apply(seg["text"])
                if hits:
                    seg["heard"], seg["text"] = seg["text"], out
                    changed += 1
                    for i, n in hits.items():
                        counts[i] = counts.get(i, 0) + n
            process["meeting_replacements"] = {"rules": len(meeting_vocab.replacements), "segments": changed,
                                               "edits": sum(counts.values()),
                                               "hits": [{"from": meeting_vocab.replacements[i][0], "to": meeting_vocab.replacements[i][1], "count": n}
                                                        for i, n in sorted(counts.items())]}
        # 名字與詞：套個人字庫的固定替換與名稱寫法（跟口述同一份），只換字、不改句子。
        # 只套在逐字稿這一次；重點、概述、小標題是模型讀換過字的逐字稿寫的，不再套第二次（避免疊字、改掉使用者要的寫法）
        if fix_words is None and models is not None and hasattr(models, "word_fixer"):
            try:
                fix_words = models.word_fixer()
            except Exception as exc:
                process.setdefault("notes", []).append(f"字庫整理沒有載入：{type(exc).__name__}")
                fix_words = None

        def fixed(text):
            if fix_words is None or not text:
                return text
            try:
                out, applied = fix_words(text)
            except Exception:
                return text
            if out != text:
                process["word_fixes"]["changed"] += 1
                process["word_fixes"]["edits"] += sum(int(row.get("count") or 1) for row in applied) or 1
            return out
        process["word_fixes"] = {"changed": 0, "edits": 0, "enabled": fix_words is not None}
        for seg in all_segs:
            if not seg.get("failed"):
                seg["text"] = fixed(seg["text"])
        step("transcript", t)

        # --- 分人（失敗只留一句原因，不影響後面）
        speakers = None
        if diarize is not None and any(not s.get("failed") for s in all_segs):
            t = now()
            speakers = run_speakers(folder, all_segs, sources, offsets, tracks + ghosts, diarize, progress, voices=voices, removed=ghost_seconds)
            if fold is not None:
                fold.guard("點名", fold.apply_marks, speakers, all_segs)
            process["speakers"] = {"status": speakers["status"], "mode": speakers.get("mode"), "tracks": speakers.get("tracks"),
                                   "count": len(speakers.get("speakers") or [])}
            step("speakers", t)

        # 中斷超過上限、錄音檔沒補足的時間：分人用的是錄音檔上的時間，分完才把之後的時間戳補回實際時間
        if any(hidden_seconds(g, float("inf")) for g in track_gaps.values()):
            for seg in all_segs:
                extra = hidden_seconds(track_gaps.get(seg["source"]), seg["start"] - offsets[seg["source"]])
                seg["start"], seg["end"] = round(seg["start"] + extra, 2), round(seg["end"] + extra, 2)
            all_segs.sort(key=lambda s: (s["start"], s["end"]))

        # 使用者改過的字（改一句、這一場的整場取代）：在重點整理之前做回去，重點才是照改過的字寫的（2026-11-28）。
        # 學起來的換字已經在上面的換字表套過了。人的修改（名字、合併、改歸屬、寫法建議）照舊在最後做回去。
        word_done, word_lost = [], []
        if word_ops:
            import meeting_edits
            from meeting_vocab import from_key as meeting_vocab_key
            learned = {(meeting_vocab_key(a), b) for a, b in (meeting_vocab.replacements if meeting_vocab is not None else [])}
            word_done, word_lost = meeting_edits.apply_word_edits(all_segs, word_ops, learned=learned)
            progress(f"[修改] 改過的字在整理重點之前做回去 {len(word_done)} 筆、做不回去 {len(word_lost)} 筆")

        def speaker_label(p):
            return meeting_speakers.label_of(speakers, p.get("speaker"))

        has_speakers = bool(speakers and speakers.get("status") == "ok")
        if speakers is not None or diarize is not None:
            # 只是提示（畫面之後問使用者要不要改成一個人講）；種類照明講的，引擎不自己改
            process["people"] = judge_people(speakers, all_segs, info)
        t = now()
        paragraphs = build_paragraphs(all_segs)
        for para in paragraphs:
            if not para.get("failed"):
                para["text"], found = collapse_repeats(para["text"])
                if found:
                    process["repeats"].append({"where": "paragraph", "start": para["start"], "found": found})
        speaking = {s["source"] for s in all_segs if not s.get("failed")}
        length = human_length(duration)
        notes_doc = {"version": NOTES_VERSION, "title": meta["title"], "when": meta["when"], "length": length,
                     "ok": False, "overview": "", "sections": [], "actions": [], "failed_blocks": [],
                     "breaks": [list(b) for b in breaks], "multi_source": len(speaking) > 1}
        transcript = {"title": meta["title"], "duration_seconds": round(duration, 1),
                      "tracks": {n: {"offset": round(offsets[n], 2)} for n in results}, "segments": all_segs,
                      "paragraphs": [{k: v for k, v in p.items() if k != "parts"} for p in paragraphs]}
        if speakers is not None:
            transcript["speakers"] = {"status": speakers["status"], "labels": speakers.get("labels") or {}, "file": "speakers.json"}
        write_json(folder / "transcript.json", transcript)
        render_documents(folder, meta["title"], meta["when"], length, paragraphs, notes_doc, speakers)
        step("transcript", t)

        # --- 重點整理
        ok, overview, sections, failed_blocks = False, "", [], []
        action_rows = []
        keep = {}
        gen = generate
        if summarize and paragraphs:
            t = now()
            try:
                if gen is None and models is not None:
                    gen = models.generate
                    process["models"]["summary"] = models.summary_name()
                if gen is None:
                    raise RuntimeError("沒有整理用的函式")
                ok, overview, sections, failed_blocks, action_rows = summarize_paragraphs(
                    folder, paragraphs, all_segs, speakers, has_speakers, speaker_label, kind, gen, convert, process, progress, keep=keep)
            except Exception as exc:
                process["summary"]["notes"].append(f"summary_error {type(exc).__name__}: {exc}")
                ok = False
            step("summary", t)
        elif summarize:
            process["summary"]["notes"].append("沒有逐字稿內容，略過整理")
        process["summary"]["ok"] = ok
        if ok:
            notes_doc.update(ok=True, overview=overview,
                             sections=[{"title": s["title"], "points": [{"text": p["text"], "speaker": p.get("speaker"), **({"src": p["src"]} if p.get("src") else {})}
                                                                for p in s["points"]]} for s in sections],
                             actions=action_rows, failed_blocks=[{"start": b["start"], "end": b["end"]} for b in failed_blocks])
            if kind != "talk" and keep.get("blocks") is not None:
                # 說定的事、誰說要做什麼、照議題（0.9.19）：做不成只記一句，整場照樣成功、畫面照舊版顯示
                import meeting_outline
                t = now()
                if embed is None and models is not None:
                    embed = getattr(models, "embed", None)
                notes_doc["outline"] = meeting_outline.run_step(folder, paragraphs, all_segs, keep, meeting_speakers.display_labels(speakers),
                                                                gen, embed, convert, progress, process)
                step("outline", t)
        if fold is not None:
            # 隨手記不進整理的提示（評測：放進提示就會被寫成會議中說的）；每一則原樣、帶時間，列在最後一節「你記的」
            fold.guard("隨手記", fold.add_yours, notes_doc)

        # --- 標題：使用者沒取的話，依概述與重點取一個短標題；取不出像樣的就維持預設（不讓整理失敗）
        title, title_source = meta["title"], meta["title_source"]
        if auto_title is None:
            auto_title = auto_title_enabled()
        if title_source != "user" and ok and gen is not None and kind in ("meeting", "talk") and auto_title:
            t = now()
            try:
                auto, why = make_title(overview, sections, gen, convert=convert, actions=action_rows,
                                       transcript="\n".join(p["text"] for p in paragraphs if not p.get("failed")))
            except Exception as exc:   # 保險：取標題的程式本身出錯也只是維持預設
                auto, why = None, f"error {type(exc).__name__}"
            process["title"] = {"source": "auto" if auto else "default", **({"reason": why} if why else {})}
            if auto:
                title, title_source = auto, "auto"
            progress(f"[標題] {'自動取了標題' if auto else '維持預設標題'}")
            step("title", t)
        notes_doc.update(title=title, title_source=title_source)
        if transcript.get("title") != title:
            transcript["title"] = title
            write_json(folder / "transcript.json", transcript)
        write_title_record(folder, user=title if title_source == "user" else None, auto=title if title_source == "auto" else None)
        if title_source != "user":
            # 自動標題不寫進 session.json；之前版本寫進去的（title_source＝auto）拿掉
            session_info = read_json(folder / "session.json")
            if isinstance(session_info, dict) and session_info.get("title_source") == "auto":
                want = {k: v for k, v in session_info.items() if k not in ("title", "title_source")}
                write_json(folder / "session.json", want)

        # --- 名字建議：從對話猜到的、聲音分不出是哪一位的、聽起來像「我的名字」的寫法，全部只是建議，
        #     存進 notes.json 的 suggestions 給畫面確認；三份 md 與說話人的名字一律不用它們。
        if has_speakers and infer_names and paragraphs:
            t = now()
            my_name = getattr(voices, "my_name", None) if voices is not None else None
            try:
                guesses, stats = name_guess.guess_names(paragraphs, speakers, gen if summarize else None, my_name=my_name)
            except Exception as exc:
                guesses, stats = {}, {"error": type(exc).__name__}
            notes_doc["suggestions"] = build_suggestions(speakers, guesses, all_segs)
            sug = notes_doc["suggestions"]
            process["names"] = {**stats, "suggested_names": len(sug["names"]), "suggested_fixes": len(sug["fixes"])}
            progress(f"[名字] {len(sug['names'])} 個名字建議、{len(sug['fixes'])} 個寫法建議（都要確認才會用）")
            step("names", t)
        elif has_speakers:
            notes_doc["suggestions"] = build_suggestions(speakers, {}, all_segs)
        if fold is not None and has_speakers:
            fold.guard("在場的人與點名建議", fold.add_suggestions, notes_doc, speakers)

        # --- 同音不同寫法的專有名詞：能可靠判斷才給寫法建議（meeting_terms），一樣只是建議
        if paragraphs:
            try:
                import meeting_terms
                terms = meeting_terms.term_fixes(all_segs)
            except Exception as exc:  # 建議做不成不能拖垮整理
                terms = []
                process.setdefault("notes", []).append(f"寫法建議沒有做：{type(exc).__name__}")
            if terms:
                sug = notes_doc.setdefault("suggestions", {"names": [], "fixes": []})
                for f in terms:
                    sug["fixes"].append({"id": f"f{len(sug['fixes']) + 1}", "speaker": None, **f})
            process["term_fixes"] = len(terms)
        carry_over(previous_notes, notes_doc)
        if word_done:   # 做回去的改字紀錄帶到新的 notes.json；重點是照這些改過的字寫的
            notes_doc["word_edits"] = word_done
            notes_doc["summarized_edits"] = len(word_done)

        write_json(folder / "notes.json", notes_doc)
        render_documents(folder, title, meta["when"], length, paragraphs, notes_doc, speakers)
        import meeting_outline
        meeting_outline.sync_process(notes_doc, process)
        if edits:
            lost = meeting_review.replay_edits(folder, people_ops, my_name=getattr(voices, "my_name", None) if voices is not None else None) \
                if people_ops else []
            if not people_ops:
                with contextlib.suppress(OSError):
                    (folder / meeting_review.EDITS).unlink()
            lost = word_lost + lost
            process["edits"] = {"kept": len(edits) - len(lost), "lost": lost}
            progress(f"[修改] 做回去 {len(edits) - len(lost)} 個、做不回去 {len(lost)} 個")
        process["done"] = True
        process["state"] = "done"
        process["finished"] = datetime.now().isoformat(timespec="seconds")
        return process
    except BaseException as exc:
        if isinstance(exc, Exception):
            process["failure"] = classify_failure(exc)
            progress(f"[失敗] {process['failure']['text']}")
        process["state"] = "failed"
        raise
    finally:
        process["peak_rss_mb"] = peak_rss_mb()
        process["total_seconds"] = round(sum(process["steps"].values()), 2)
        write_json(folder / "process.json", process)
        if models is not None:
            models.release()


# ---------------------------------------------------------------- 真模型

class LocalModels:
    """用 server.py 的 Engine 載入模型：辨識（Whisper）、整理（Qwen3 4B，關閉思考、溫度 0）。兩個不同時佔記憶體。"""

    def __init__(self, engine=None, progress=lambda m: None):
        self._engine = engine
        self.progress = progress
        self._prompt = None
        self._terms = []

    def set_terms(self, terms):
        self._terms = list(terms or [])
        self._prompt = None

    @property
    def engine(self):
        if self._engine is None:
            import server
            self._engine = server.Engine(progress=self.progress, read_only_learning=True)
        return self._engine

    def meeting_vocab(self):
        """資料目錄裡的會議用詞與會議專用換字（meeting-terms.json）；辨識提示與換字用同一份。"""
        if getattr(self, "_vocab", None) is None:
            import meeting_vocab
            self._vocab = meeting_vocab.from_engine(self.engine)
        return self._vocab

    def word_fixer(self):
        """會議逐字稿與筆記套的「名字與詞」整理（只換字，跟口述同一份字庫）。"""
        import meeting_words
        return meeting_words.fixer_from_engine(self.engine)

    def asr_name(self):
        override = os.environ.get("OWNVOICE_MEETING_ASR_PATH")
        if override:
            return os.path.basename(override.rstrip("/"))
        return self.engine.registry.role("ownvoice.asr")["model"]

    def summary_name(self):
        return self.engine.registry.role("ownvoice.rewrite")["model"]

    def asr_prompt(self):
        if self._prompt is None:
            import server
            import meeting_asr
            # 場次詞彙排在最前面；提示總長度仍由 vocabulary.asr_prompt 的上限控制。組法跟會議中辨識共用（meeting_asr）。
            self._prompt = meeting_asr.build_prompt(self.engine, self._terms, count_tokens=server.whisper_token_counter(),
                                                    meeting_terms=self.meeting_vocab().terms)
        return self._prompt

    def check_asr(self):
        """辨識模型在不在（要辨識之前先看，不在就丟 ModelMissingError，不要每一小段都失敗、最後產出空的逐字稿）。"""
        override = os.environ.get("OWNVOICE_MEETING_ASR_PATH")
        if override:
            if not Path(override).is_dir():
                raise ModelMissingError(f"找不到辨識模型資料夾：{override}")
            return
        try:
            self.engine.registry.local_path("ownvoice.asr")
        except FileNotFoundError as exc:
            raise ModelMissingError(str(exc)) from exc

    def recognize(self, audio, use_prompt=True):
        import meeting_asr
        # 實驗用：OWNVOICE_MEETING_ASR_PATH 指到另一個本機 Whisper 模型資料夾，就用它重聽（會後處理不趕時間，可以換大一號的模型比準確度）
        path = os.environ.get("OWNVOICE_MEETING_ASR_PATH") or self.engine.prepare("ownvoice.asr", report_progress=False)
        result = meeting_asr.decode(path, audio, self.asr_prompt() if use_prompt else None)
        return {"segments": result.get("segments") or []}

    def unload_asr(self):
        self.engine.unload()

    def generate(self, system, user, max_tokens=400):
        from mlx_lm import generate
        from mlx_lm.sample_utils import make_sampler
        e = self.engine
        if e.active_role != "ownvoice.rewrite":
            e.prepare("ownvoice.rewrite", report_progress=False)
        messages = [{"role": "system", "content": system}, {"role": "user", "content": user}]
        prompt = e.tokenizer.apply_chat_template(messages, tokenize=False, add_generation_prompt=True, enable_thinking=False)
        return generate(e.model, e.tokenizer, prompt=prompt, max_tokens=max_tokens, sampler=make_sampler(temp=0.0), verbose=False)

    def embed(self, texts):
        """每段文字一個向量：整理模型最後一層（正規化後）的隱藏狀態取平均。不另外載模型（議題分界用，meeting_outline）。"""
        import mlx.core as mx
        import numpy as np
        e = self.engine
        if e.active_role != "ownvoice.rewrite":
            e.prepare("ownvoice.rewrite", report_progress=False)
        out = []
        for text in texts:
            ids = e.tokenizer.encode(text or " ")
            h = e.model.model(mx.array([ids]))
            v = mx.mean(h[0].astype(mx.float32), axis=0)
            mx.eval(v)
            out.append(np.array(v))
        return out

    def release(self):
        if self._engine is not None:
            self._engine.unload()
