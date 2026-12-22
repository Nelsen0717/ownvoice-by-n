"""電腦聲音那條幾乎沒聲音時，會後整理成功之後自動清掉那條錄音（0.9.17，2026-11 定案：自動清掉）。

背景：他多半面對面開會或一個人試講，電腦聲音那條佔會議錄音的一半，卻整場只有幾秒有聲音（多半是通知音效）。

只在 meeting_process.py 平常那條路「整理成功」之後呼叫 after_processing；條件全部符合才刪：
- 錄音核心量到的有聲秒數（meeting.system_sound_seconds）是個數字，不到 MAX_SECONDS 秒、而且不到整場長度的 MAX_SHARE；
- 這一輪整理成功（process.json 是 done、逐字稿與記錄都在）；只重整重點、--redo-asr 都不刪；
- 沒有被關掉（--keep-system-audio、環境變數 OWNVOICE_KEEP_SYSTEM_AUDIO=1）；
- 麥克風那條在、而且不是空的（不能把唯一的錄音刪掉）。
刪之前先把結果寫進 process.json 的 system_audio，寫好才刪；刪到一半被砍，下次拿到這一場的鎖時（settle_pending）
只補刪那一筆記下的檔名（大小也要對得上）。不刪時寫 {"removed": false, "why": 白話一句}。

刪掉的是 system.wav、接著錄的 system.N.wav，以及整理時拼出來的 joined/system.wav（同一份聲音的複本）；
時間軸（.timeline.jsonl）、辨識暫存（chunks/）、joined/system.json 都留著：之後重新整理靠它們把那一條已經聽出來的句子留住
（見 meeting.removed_tracks）。

刪之前記下短聲音的特徵（bursts）：前後都是數位靜音（樣本全 0）的每一小段有聲區間的開始、長度、峰值、樣本雜湊，
只記數字與雜湊、不存聲音。

0.9.18：同一場裡重複出現、樣本位元完全相同、不超過 REPEAT_MAX_S 秒的短聲音（提示音）不轉成文字（repeated_sounds、MaskedSource）。
活人講話不可能兩次位元完全相同；只出現一次的不動。判定跟 bursts 用同一套切法與雜湊（_burst_spans、_span_hash）。
遮罩只在整理時讀電腦聲音那條的地方套上（meeting.process_session 的辨識與切塊、meeting_speakers.diarize_track 的分人），
system.wav 本身不改。"""
import hashlib
import os
import re
from datetime import datetime
from pathlib import Path

import meeting

MAX_SECONDS = 30.0
MAX_SHARE = 0.005
KEEP_ENV = "OWNVOICE_KEEP_SYSTEM_AUDIO"
TRACK = "system"
MAX_BURSTS = 200
SILENCE_GAP_S = 0.1   # 樣本連續是 0 至少這麼久才算「中間斷開」：聲音本身穿過 0 的那幾個樣本不算
FIELD = "system_audio"
REPEAT_MAX_S = 5.0    # 提示音最長幾秒（含）
REPEAT_MIN_COUNT = 2  # 同一個雜湊在這一場至少出現幾次才算提示音
SOUNDS_FIELD = "system_sounds"
OWN_FILE = re.compile(r"^(?:system(?:\.\d{1,3})?\.wav|joined/system\.wav)$")


def keep_requested(flag=False):
    return bool(flag) or os.environ.get(KEEP_ENV) == "1"


def own_file(folder, name):
    """這個名字真的是這一場自己的電腦聲音錄音檔嗎。回 (路徑, None)：可以動；(None, None)：不在；(None, 白話一句)：不能動。
    每一個會刪檔的地方都先過這一關（2026-11-28 非作者驗收第四輪）：
    - 名字整個符合 system.wav／system.N.wav／joined/system.wav（fullmatch：結尾多一個換行也不算）；
    - 檔案本身與它的上層資料夾都不是捷徑；
    - 解析成真實路徑後，上層就是這一場的資料夾本身，或它底下真的那個 joined 資料夾；
    - 是一般檔案（不是資料夾）。"""
    folder = Path(folder)
    if not isinstance(name, str) or not OWN_FILE.fullmatch(name):
        return None, "名字不是電腦聲音那條的錄音檔"
    path = folder / name
    parent = path.parent
    try:
        if not path.exists() and not path.is_symlink():
            return None, None
        if path.is_symlink():
            return None, f"{name} 是捷徑"
        if parent != folder and parent.is_symlink():
            return None, f"{parent.name} 資料夾是捷徑"
        real = folder.resolve(strict=True)
        allowed = {real}
        if (folder / "joined").is_dir() and not (folder / "joined").is_symlink():
            allowed.add((folder / "joined").resolve(strict=True))
        if path.resolve(strict=True).parent not in allowed or (parent != folder and parent.resolve(strict=True) != real / "joined"):
            return None, f"{name} 不在這一場的資料夾裡"
        if not path.is_file():
            return None, f"{name} 不是一般的檔案"
    except OSError as exc:
        return None, f"{name} 讀不到（{type(exc).__name__}）"
    return path, None


def scan_files(folder):
    """這一場電腦聲音那條的錄音檔：([(相對路徑, 位元組)], [不能動的白話一句])。只認 system.wav、system.N.wav、joined/system.wav。"""
    folder = Path(folder)
    out, problems = [], []
    names = []
    for tr in meeting.find_tracks(folder):
        if tr["name"] == TRACK:
            names += [Path(part["wav"]).name for part in tr["parts"]]
    if names:
        names.append(f"joined/{TRACK}.wav")
    for name in names:
        path, why = own_file(folder, name)
        if path is not None:
            try:
                out.append((name, path.stat().st_size))
            except OSError as exc:
                problems.append(f"{name} 讀不到（{type(exc).__name__}）")
        elif why:
            problems.append(why)
    if not any(n != f"joined/{TRACK}.wav" for n, _ in out):
        out = []   # 只剩拼好的複本、原本的錄音都不在：不算有這條錄音
    return out, problems


def system_files(folder):
    """這一場可以動的電腦聲音錄音檔：[(相對路徑, 位元組)]（不能動的不列）。"""
    return scan_files(folder)[0]


def present(folder):
    """讀的時候現算：電腦聲音那條的錄音現在在不在這一場的資料夾裡（使用者事後放回來也算在）。"""
    folder = Path(folder)
    for tr in meeting.find_tracks(folder):
        if tr["name"] == TRACK and any(Path(part["wav"]).is_file() for part in tr["parts"]):
            return True
    return False


def view(folder):
    """畫面用的一格：沒有紀錄回 None；清掉過回 {"removed": true, "present": 現在在不在, "sound_seconds"}；
    沒清回 {"removed": false, "present": ..., "why"}。present 為真時畫面不說「已清掉」、那一條照常可以聽。"""
    record = _read(folder, "process.json").get(FIELD)
    if not isinstance(record, dict) or not isinstance(record.get("removed"), bool):
        return None
    if record["removed"]:
        return {"removed": True, "present": present(folder), "sound_seconds": record.get("sound_seconds")}
    return {"removed": False, "present": present(folder), "why": record.get("why")}


def sounds_view(folder):
    """畫面用的一格（0.9.18）：{"skipped": 幾次, "kinds": 幾種, "seconds": 加起來幾秒}，三個都是非負、有限的數字。
    process.json 沒有 system_sounds（0.9.18 之前整理的場次）或格式不對（負數、不是數字、次數比種類少…）一律回 None，
    畫面不會拿壞掉的數字寫句子。沒有遮的是 {"skipped": 0, "kinds": 0, "seconds": 0.0}。"""
    import math
    record = _read(folder, "process.json").get(SOUNDS_FIELD)
    if not isinstance(record, dict):
        return None

    def count(v):
        return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else None
    skipped = count(record.get("skipped"))
    if skipped is None:
        return None
    if skipped == 0:
        return {"skipped": 0, "kinds": 0, "seconds": 0.0}
    kinds, seconds = count(record.get("kinds")), record.get("seconds")
    if kinds is None or not 1 <= kinds <= skipped or isinstance(seconds, bool) or not isinstance(seconds, (int, float)) \
            or not math.isfinite(seconds) or seconds < 0:
        return None
    return {"skipped": skipped, "kinds": kinds, "seconds": float(seconds)}


def mic_has_audio(folder):
    """麥克風那條至少有一段讀得出聲音樣本。"""
    for tr in meeting.find_tracks(folder):
        if tr["name"] != "mic":
            continue
        for part in tr["parts"]:
            try:
                if meeting.WavSource(part["wav"]).frames > 0:
                    return True
            except Exception:
                continue
    return False


def _length(seconds):
    if seconds < 1:
        return "不到 1 秒"
    if seconds < 59.5:
        return f"{seconds:.0f} 秒"
    return f"{seconds / 60:.0f} 分鐘"


def _read(folder, name):
    data = meeting.read_json(Path(folder) / name)
    return data if isinstance(data, dict) else {}


def _total_seconds(folder, session):
    transcript = _read(folder, "transcript.json")
    total = transcript.get("duration_seconds")
    if isinstance(total, (int, float)) and not isinstance(total, bool) and total > 0:
        return float(total)
    total = session.get("seconds")
    if isinstance(total, (int, float)) and not isinstance(total, bool) and total > 0:
        return float(total)
    return None


def why_keep(folder, keep=False, redo=False):
    """不刪的話回 (白話一句, sound, share)；可以刪回 (None, sound, share)。"""
    folder = Path(folder)
    session = _read(folder, "session.json")
    sound = meeting.system_sound_seconds(session)
    total = _total_seconds(folder, session)
    share = round(sound / total, 4) if sound is not None and total else None
    if keep_requested(keep):
        return "設定裡關掉了自動清，電腦聲音那條錄音留著", sound, share
    if redo:
        return "這次是重新辨識，不動錄音；電腦聲音那條錄音留著", sound, share
    if not mic_has_audio(folder):
        return "麥克風那條錄音不在或是空的，電腦聲音那條是唯一的錄音，留著", sound, share
    if sound is None:
        return "錄音時沒有量到電腦那邊有多少聲音，留著", sound, share
    if sound >= MAX_SECONDS:
        return f"電腦那邊有 {_length(sound)}有聲音，留著", sound, share
    if not total:
        return "量不到整場有多長，留著", sound, share
    if share is None or sound / total >= MAX_SHARE:
        return f"電腦那邊{'只有' if sound < 1 else '有 '}{_length(sound)}有聲音，以這場的長度不算少（佔 {sound / total * 100:.1f}%），留著", sound, share
    return None, sound, share


def _source(folder, files):
    """拿來量短聲音的那一份：有拼好的就用拼好的（跟逐字稿同一條時間），不然用 system.wav。"""
    names = [n for n, _ in files]
    pick = f"joined/{TRACK}.wav" if f"joined/{TRACK}.wav" in names else f"{TRACK}.wav" if f"{TRACK}.wav" in names else names[0]
    return meeting.WavSource(Path(folder) / pick)


def _burst_spans(source, gap_s=SILENCE_GAP_S):
    """前後都是數位靜音的每一小段有聲區間：[(第一個非 0 樣本, 最後一個非 0 樣本)]（樣本編號，含兩端）。"""
    import numpy as np
    sr = meeting.SR
    gap = int(round(gap_s * sr))
    spans, cur = [], None
    step = sr * 60
    for a in range(0, source.frames, step):
        x = source.read(a / sr, min(source.frames, a + step) / sr)
        idx = np.flatnonzero(x) + a
        if not idx.size:
            continue
        if cur is not None and idx[0] - cur[1] > gap:
            spans.append(tuple(cur))
            cur = None
        if cur is None:
            cur = [int(idx[0]), int(idx[0])]
        for b in np.flatnonzero(np.diff(idx) > gap):
            cur[1] = int(idx[b])
            spans.append(tuple(cur))
            cur = [int(idx[b + 1]), int(idx[b + 1])]
        cur[1] = int(idx[-1])
    if cur is not None:
        spans.append(tuple(cur))
    return spans


def _span_pcm(source, s, e):
    import numpy as np
    sr = meeting.SR
    x = source.read(s / sr, (e + 1) / sr)
    return np.clip(np.round(x * 32768.0), -32768, 32767).astype("<i2")


def _span_hash(pcm):
    return hashlib.sha256(pcm.tobytes()).hexdigest()[:16]


def scan_bursts(source, offset=0.0, limit=MAX_BURSTS, gap_s=SILENCE_GAP_S):
    """前後都是數位靜音的每一小段有聲區間 → ([{start, seconds, peak_db, hash}], 總共幾段)。
    start 是整場的秒數（加上這一條的位移）；hash 是那一段 16-bit 樣本（第一個到最後一個不是 0 的樣本）的 sha256 前 16 碼。"""
    import numpy as np
    sr = meeting.SR
    spans = _burst_spans(source, gap_s)
    out = []
    for s, e in spans[:limit]:
        pcm = _span_pcm(source, s, e)
        peak = int(np.abs(pcm.astype("int32")).max()) if pcm.size else 0
        out.append({"start": round(s / sr + offset, 2), "seconds": round((e + 1 - s) / sr, 3),
                    "peak_db": round(20 * np.log10(max(peak, 1) / 32768.0), 1),
                    "hash": _span_hash(pcm)})
    return out, len(spans)


def repeated_sounds(source, max_s=REPEAT_MAX_S, min_count=REPEAT_MIN_COUNT, gap_s=SILENCE_GAP_S):
    """這一條裡的提示音（0.9.18）：前後都是數位靜音、不超過 max_s 秒、同一個樣本雜湊在這一條出現 min_count 次以上的小段。
    回傳 [(開始樣本, 結束樣本（不含）, 雜湊)]，照時間排。超過 max_s 秒的不算雜湊、永遠不算；只出現一次的不算。"""
    sr = meeting.SR
    rows = []
    for s, e in _burst_spans(source, gap_s):
        if (e + 1 - s) / sr <= max_s:
            rows.append((s, e + 1, _span_hash(_span_pcm(source, s, e))))
    counts = {}
    for _, _, h in rows:
        counts[h] = counts.get(h, 0) + 1
    return [r for r in rows if counts[r[2]] >= min_count]


def mask_signature(spans):
    """遮掉哪幾段的指紋（樣本編號，精確）：辨識暫存與分人暫存的鑰匙用它，遮罩一變就對不上。"""
    import json
    body = json.dumps([[int(s), int(e)] for s, e, *_ in spans], separators=(",", ":"))
    return hashlib.sha256(body.encode()).hexdigest()[:16]


def sounds_record(spans, true_time=None, limit=MAX_BURSTS):
    """process.json 的 system_sounds：沒有就 {"skipped": 0}（寫法固定）；有就加 kinds、seconds、spans（最多 limit 筆）。
    true_time：這一條第 t 秒 → 整場的秒數（跟逐字稿同一條時間）；不給就照這一條自己的秒數。"""
    if not spans:
        return {"skipped": 0}
    sr = meeting.SR
    at = true_time or (lambda t: t)
    return {"skipped": len(spans), "kinds": len({h for _, _, h in spans}),
            "seconds": round(sum(e - s for s, e, _ in spans) / sr, 1),
            "spans": [{"start": round(at(s / sr), 2), "seconds": round((e - s) / sr, 3), "hash": h} for s, e, h in spans[:limit]]}


class MaskedSource:
    """讀起來跟 meeting.WavSource 一樣，只是 spans 那幾段（樣本編號，[開始, 結束)）讀出來全是 0。錄音檔不動。"""

    def __init__(self, base, spans):
        self.base = base
        self.spans = sorted((int(s), int(e)) for s, e, *_ in spans)
        self._starts = [s for s, _ in self.spans]

    def __getattr__(self, name):
        return getattr(self.base, name)

    @property
    def frames(self):
        return self.base.frames

    @property
    def seconds(self):
        return self.base.seconds

    def read(self, start_s, end_s):
        import bisect
        x = self.base.read(start_s, end_s)
        if not len(x) or not self.spans:
            return x
        a = max(0, int(round(start_s * meeting.SR)))
        b = a + len(x)
        i = max(0, bisect.bisect_right(self._starts, a) - 1)
        for s, e in self.spans[i:]:
            if s >= b:
                break
            if e > a:
                x[max(s, a) - a:min(e, b) - a] = 0.0
        return x

    def overlaps(self, start_s, end_s):
        """[start_s, end_s) 這一塊碰到的遮罩（秒，三位小數）；沒碰到回 None。跟 read 用同一套四捨五入。"""
        sr = meeting.SR
        a = max(0, int(round(start_s * sr)))
        b = min(self.base.frames, int(round(end_s * sr)))
        hit = [[round(s / sr, 3), round(e / sr, 3)] for s, e in self.spans if s < b and e > a]
        return hit or None


def _write(folder, record):
    path = Path(folder) / "process.json"
    process = _read(folder, "process.json")
    process[FIELD] = record
    meeting.write_json(path, process)


def _pending_record(folder):
    """記了要刪、還沒記完成的那一筆；其他情況（沒紀錄、沒要刪、已經刪完）回 None。"""
    record = _read(folder, "process.json").get(FIELD)
    if not isinstance(record, dict) or record.get("removed") is not True or record.get("settled") is True \
            or not isinstance(record.get("files"), list):
        return None
    return record


def pending(folder):
    """記了要刪、還沒記完成，而且記下的檔還有一個在（只看檔名，便宜）。刪完記了完成之後，放回來的檔是使用者的，永遠不算。"""
    record = _pending_record(folder)
    return bool(record) and any(isinstance(row, dict) and isinstance(row.get("name"), str) and OWN_FILE.fullmatch(row["name"])
                                and (Path(folder) / row["name"]).exists() for row in record["files"])


def settle_pending(folder):
    """記了要刪、還沒記完成（寫好紀錄後、刪完前被砍）：只補刪記下、過得了 own_file 而且大小一樣的檔。
    這一輪該刪的都處理完就記 settled（之後永遠不再補刪）；不能動的記進 not_removed（白話一句）。回傳補刪幾個。"""
    folder = Path(folder)
    record = _pending_record(folder)
    if record is None:
        return 0
    n, skipped, retry = 0, [], False
    for row in record["files"]:
        name = row.get("name") if isinstance(row, dict) else None
        path, why = own_file(folder, name)
        if path is None:
            if why:
                skipped.append({"name": name if isinstance(name, str) else repr(name), "why": f"{why}，不刪"})
            continue
        try:
            if path.stat().st_size != row.get("bytes"):
                skipped.append({"name": name, "why": "大小跟記下的不一樣，不是當時那個檔，不刪"})
                continue
            path.unlink()
            n += 1
        except OSError:
            retry = True   # 這次刪不掉（例如權限）：不記完成，下次再試
    if not retry:
        record["settled"] = True
        if skipped:
            record["not_removed"] = skipped
        _write(folder, record)
    return n


def _succeeded(folder):
    process = _read(folder, "process.json")
    return (process.get("state") == "done" and process.get("done") is True
            and (Path(folder) / "transcript.json").is_file() and (Path(folder) / "notes.json").is_file())


def after_processing(folder, keep=False, redo=False, progress=print):
    """會後整理（平常那條路）成功之後呼叫（拿著這一場的鎖）。回傳寫進 process.json 的那一筆；這一輪沒成功就什麼都不做、回 None。"""
    folder = Path(folder)
    if not _succeeded(folder):
        return None
    existing = _read(folder, "process.json").get(FIELD)
    if isinstance(existing, dict) and existing.get("removed") is True:
        settle_pending(folder)   # 上一輪清掉的紀錄帶過來了：檔要是還在（刪到一半被砍）補刪
        return existing
    files, problems = scan_files(folder)
    if problems:
        record = {"removed": False, "why": "電腦聲音那條的錄音有檔案是捷徑或不在這一場的資料夾裡，不動它，留著"}
        _write(folder, record)
        progress(f"[電腦聲音] 不清：{'；'.join(problems)}")
        return record
    if not files:
        if any(g["name"] == TRACK for g in meeting.removed_tracks(folder)):
            # 錄音在這之前就不在了（例如手動刪掉）：照樣記成已清掉，畫面才講得清楚
            session = _read(folder, "session.json")
            sound = meeting.system_sound_seconds(session)
            total = _total_seconds(folder, session)
            record = {"removed": True, "earlier": True, "settled": True, "sound_seconds": sound,
                      "share": round(sound / total, 4) if sound is not None and total else None}
        else:
            record = {"removed": False, "why": "這一場沒有電腦聲音那條錄音"}
        _write(folder, record)
        return record
    why, sound, share = why_keep(folder, keep=keep, redo=redo)
    if why:
        record = {"removed": False, "why": why}
        _write(folder, record)
        progress(f"[電腦聲音] 不清：{why}")
        return record
    offset = ((_read(folder, "process.json").get("tracks") or {}).get(TRACK) or {}).get("offset") or 0.0
    try:
        bursts, count = scan_bursts(_source(folder, files), offset=float(offset))
    except Exception as exc:   # 量不了特徵就不刪（之後還想拿它確認是不是同一個音效）
        record = {"removed": False, "why": f"讀不了電腦聲音那條錄音（{type(exc).__name__}），留著"}
        _write(folder, record)
        return record
    seconds = ((_read(folder, "process.json").get("tracks") or {}).get(TRACK) or {}).get("seconds")
    record = {"removed": True, "at": datetime.now().isoformat(timespec="seconds"), "sound_seconds": sound, "share": share,
              **({"track_seconds": seconds} if meeting._num(seconds) else {}),
              "bytes": sum(b for _, b in files), "files": [{"name": n, "bytes": b} for n, b in files],
              "bursts": bursts, **({"bursts_total": count} if count > len(bursts) else {})}
    _write(folder, record)   # 先寫紀錄、寫好才刪（settled 還沒記：刪到一半被砍，下次拿鎖補刪）
    removed = settle_pending(folder)
    record = _read(folder, "process.json").get(FIELD) or record
    progress(f"[電腦聲音] 整場只有 {sound} 秒有聲音，清掉 {removed} 個錄音檔（{record['bytes']} 位元組）")
    return record
