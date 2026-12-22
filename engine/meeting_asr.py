"""會議辨識共用的一小塊：組提示、解碼選項、重用鑰匙、`<場次>/live/asr/` 的讀寫。

會後整理（meeting.LocalModels）與會議中辨識（meeting_live）都從這裡拿提示與解碼參數，
兩邊解同一塊聲音時參數一致，會議中的結果之後才可能重用（重用本身在下一批做）。

這個檔不匯入 server.py：口述引擎是以 `__main__` 執行，在那個行程裡 `import server`
會再載一份。需要 Whisper 的提示長度計數時，由呼叫端把 count_tokens 傳進來。
"""
import hashlib
import json
import math
import os
from pathlib import Path

# 解碼選項：改了任何一個就把 DECODE_VERSION 往上加，舊的會議中結果自動不重用。
DECODE_VERSION = "d1"
DECODE_OPTIONS = {"language": "zh", "verbose": False, "condition_on_previous_text": False}
PROMPT_QUOTAS = (80, 80, 80)   # 場次詞彙、學到的寫法、個人詞，各自最多的 token 數；剩下給內建字庫

# 「要不要升溫重試」的門檻，跟 server.py 的 WHISPER_* 相同（測試會核對兩邊一致）。
COMPRESSION_LIMIT = 2.4
LOGPROB_LIMIT = -1.0
NO_SPEECH_LIMIT = 0.6

LIVE_ASR_VERSION = 1
LIVE_DIR_MODE = 0o700
LIVE_FILE_MODE = 0o600


# ---------------------------------------------------------------- 提示

def learned_spellings(engine):
    """口述學到的寫法（不含限定前後文的用詞），最近確認的排前面。"""
    rows = (r for r in engine.automatic_edits.status()["active_terms"] if r.get("kind") != "contextual_wording")
    return [r["after"] for r in sorted(rows, key=lambda r: r.get("last_seen", ""), reverse=True)]


def build_prompt(engine, session_terms=(), count_tokens=None, meeting_terms=None):
    """會議用的辨識提示：場次詞彙排最前面，接著會議用詞（meeting-terms.json）、學到的寫法、個人詞、內建字庫。
    總長度由 vocabulary.asr_prompt 控制。meeting_terms 是 None 時從 Engine 的資料目錄讀；沒有會議用詞時跟以前逐字相同。"""
    from vocabulary import asr_prompt
    if meeting_terms is None:
        import meeting_vocab
        meeting_terms = meeting_vocab.from_engine(engine).terms
    meeting_terms = list(meeting_terms or [])
    learned, personal, builtin = learned_spellings(engine), engine.vocabulary.get("personal", []), engine.vocabulary["terms"]
    if not meeting_terms:
        return asr_prompt(list(session_terms or []), learned, personal, builtin, count_tokens=count_tokens, quotas=PROMPT_QUOTAS)
    quotas = meeting_quotas(session_terms, meeting_terms, count_tokens)
    prompt = asr_prompt(list(session_terms or []), meeting_terms, learned, personal, builtin, count_tokens=count_tokens, quotas=quotas)
    floor = personal_floor(session_terms, personal, count_tokens)
    if not floor or _has_all(prompt, floor):
        return prompt
    # 個人詞的保底放不進去：從學到的寫法放得進去的那些裡，從最後面一個一個拿掉，直到保底的個人詞都放得進去。
    # 順序、會議用詞、場次詞彙都不動；保底本來就放得進去時（上面那一行）輸出跟以前一模一樣。
    kept = _chosen(prompt, learned)
    while kept:
        kept.pop()
        trial = asr_prompt(list(session_terms or []), meeting_terms, kept, personal, builtin, count_tokens=count_tokens, quotas=quotas)
        if _has_all(trial, floor):
            return trial
    return prompt   # 場次詞彙與會議用詞就佔滿了：騰不出來就維持原本的（不白白拿掉學到的寫法）


def _chosen(prompt, terms):
    from vocabulary import ASR_PROMPT_LEAD, _term_key
    body = {_term_key(t) for t in (prompt or "")[len(ASR_PROMPT_LEAD):].split("、") if t}
    return [t for t in terms if isinstance(t, str) and _term_key(t) in body]


def _has_all(prompt, terms):
    return len(_chosen(prompt, terms)) == len(terms)


# 個人字庫的保底（2026-11-28）：會議用詞多、又有學到的寫法時，個人詞會被擠到一個都放不進去（27 個會議用詞＋20 個學到的寫法
# 實算是 0 個）。前面幾個個人詞（最多 PERSONAL_FLOOR 個 token）一定放得進去：要騰位置時讓學到的寫法少放幾個。只用在有會議用詞時。
PERSONAL_FLOOR = 40


def personal_floor(session_terms, personal, count_tokens=None):
    from vocabulary import ASR_PROMPT_LEAD, _term_key, estimate_tokens
    count = count_tokens or estimate_tokens
    taken = {_term_key(t) for t in session_terms or () if isinstance(t, str) and t.strip()}
    chosen, base = [], count(ASR_PROMPT_LEAD + "")
    for term in personal or ():
        if not isinstance(term, str) or not term.strip() or len(term) > 40 or _term_key(term) in taken:
            continue
        if count(ASR_PROMPT_LEAD + "、".join(chosen + [term])) - base > PERSONAL_FLOOR:
            continue
        taken.add(_term_key(term))
        chosen.append(term)
    return chosen


# 有會議用詞時的配額：場次詞彙 80；會議用詞用多少佔多少（它自己全部的長度，不預先切死）；
# 場次詞彙沒用完的、會議用詞沒用完的照原本的方式往下傳，學到的寫法 80、個人詞 80，剩下給內建。總長上限不變（223 token）。
def meeting_quotas(session_terms, meeting_terms, count_tokens=None):
    from vocabulary import ASR_PROMPT_LEAD, estimate_tokens
    count = count_tokens or estimate_tokens
    head = [t for t in (session_terms or []) if isinstance(t, str) and t.strip()]
    need = count(ASR_PROMPT_LEAD + "、".join(head + list(meeting_terms))) - count(ASR_PROMPT_LEAD + "、".join(head)) + 4
    return (PROMPT_QUOTAS[0], max(0, need)) + tuple(PROMPT_QUOTAS[1:])


def prompt_fit(prompt, terms):
    """提示裡實際放進去的會議用詞有幾個、放不下幾個（重複的詞算放進去）。"""
    from vocabulary import ASR_PROMPT_LEAD, _term_key
    body = (prompt or "")[len(ASR_PROMPT_LEAD):] if (prompt or "").startswith(ASR_PROMPT_LEAD) else (prompt or "")
    chosen = {_term_key(t) for t in body.split("、") if t}
    fit = sum(1 for t in terms if _term_key(t) in chosen)
    return {"fit": fit, "left_out": len(terms) - fit}


# ---------------------------------------------------------------- 解碼

def decode(model_path, audio, prompt, **extra):
    """跟會後整理同一組參數呼叫 mlx_whisper；extra 只給會議中辨識用（temperature、sample_len）。"""
    import mlx_whisper
    return mlx_whisper.transcribe(audio, path_or_hf_repo=str(model_path), initial_prompt=prompt, **DECODE_OPTIONS, **extra)


def failing_segments(segments):
    """依 Whisper 自己的門檻沒過的片段（判斷式跟 server.py 邊說邊辨識的相同）。

    要看整塊裡每一個 30 秒窗的每一個片段：一塊最長 29.5 秒，mlx_whisper 有時會再往後解一小窗，
    先期實驗 214 塊裡有 3 塊是第二窗才沒過。"""
    return [row for row in segments or []
            if float(row.get("compression_ratio", 0) or 0) > COMPRESSION_LIMIT or
            (float(row.get("avg_logprob", 0) or 0) < LOGPROB_LIMIT and float(row.get("no_speech_prob", 0) or 0) <= NO_SPEECH_LIMIT)]


def needs_retry(raw):
    """只用溫度 0 解出來的結果，照預設溫度序列會不會再升溫重試。會的話這一塊整塊不重用。"""
    return bool(failing_segments((raw or {}).get("segments")))


# ---------------------------------------------------------------- 鑰匙

SEGMENT_KEYS = ("id", "seek", "start", "end", "text", "tokens", "temperature", "avg_logprob", "compression_ratio", "no_speech_prob")


def slim_result(raw):
    """存檔用的原始結果：每個片段只留解碼本身的欄位（tokens 轉成整數清單）。"""
    segments = []
    for seg in (raw or {}).get("segments") or []:
        row = {}
        for key in SEGMENT_KEYS:
            value = seg.get(key)
            row[key] = [int(t) for t in value] if key == "tokens" and value is not None else value
        segments.append(row)
    return {"text": (raw or {}).get("text"), "language": (raw or {}).get("language"), "segments": segments}


def package_versions():
    from importlib import metadata
    out = {}
    for name in ("mlx-whisper", "mlx"):
        try:
            out[name] = metadata.version(name)
        except metadata.PackageNotFoundError:
            out[name] = None
    return out


def model_signature(model_path):
    """辨識模型的身分：下載紀錄的 repo 與 revision、每個權重與設定檔的大小與修改時間，加上套件版本。"""
    path = Path(model_path)
    receipt = {}
    try:
        receipt = json.loads((path / "ownvoice-download.json").read_text())
    except (OSError, ValueError):
        pass
    files = []
    try:
        for f in sorted(path.iterdir()):
            if f.suffix in (".safetensors", ".npz", ".json", ".bin") and f.is_file():
                st = f.stat()
                files.append([f.name, st.st_size, int(st.st_mtime)])
    except OSError:
        pass
    ident = {"model": receipt.get("model") or path.name, "revision": receipt.get("revision"), "files": files,
             "packages": package_versions()}
    return hashlib.sha256(json.dumps(ident, sort_keys=True).encode()).hexdigest()


def audio_digest(audio):
    """這一塊聲音（正規化之前、照 WavSource.read 讀出來的 float32）的 sha256。"""
    import numpy as np
    return hashlib.sha256(np.ascontiguousarray(audio, dtype="<f4").tobytes()).hexdigest()


def key_parts(item, audio, prompt, model_sig):
    """重用鑰匙的每一項（各自是雜湊或短字串，不含逐字內容）。存進 live/asr，對不上時講得出是哪一項。"""
    return {"v": LIVE_ASR_VERSION, "start": round(float(item["start"]), 3), "end": round(float(item["end"]), 3),
            "audio": audio_digest(audio), "prompt": hashlib.sha256((prompt or "").encode("utf-8")).hexdigest(),
            "model": model_sig, "decode": DECODE_VERSION, "options": DECODE_OPTIONS}


def key_of(parts):
    return hashlib.sha256(json.dumps(parts, sort_keys=True).encode()).hexdigest()


def chunk_key(item, audio, prompt, model_sig):
    """一塊聲音的重用鑰匙：切點、聲音雜湊、提示、模型、解碼選項。任何一樣不同就對不上。"""
    return key_of(key_parts(item, audio, prompt, model_sig))


# ---------------------------------------------------------------- 會後重用（E4）

REUSE_ENV = "OWNVOICE_MEETING_LIVE_REUSE"
PART_REASON = (("start", "cut"), ("end", "cut"), ("audio", "audio"), ("prompt", "prompt"), ("model", "model"),
               ("decode", "decode"), ("options", "decode"), ("v", "decode"))


def reuse_enabled():
    """會後整理要不要重用會議中解好的結果。這一批預設關：環境變數設成 1 才開，0 或沒設都是關。"""
    return os.environ.get(REUSE_ENV) == "1"


class LiveReuse:
    """會後整理（recognize_track）辨識一塊之前先問這裡：live/asr 有這一塊、鑰匙每一項都對上、整塊每個 30 秒窗都是
    溫度 0 一次通過，才把會議中的原始結果交出去。只記次數，不記內容。"""

    def __init__(self, folder, model_sig):
        self.folder = Path(folder)
        self.model_sig = model_sig
        self.stats = {"reused": 0, "decoded": 0, "mismatch": {}}

    def _miss(self, reason):
        self.stats["mismatch"][reason] = self.stats["mismatch"].get(reason, 0) + 1
        self.stats["decoded"] += 1
        return None

    def lookup(self, track, item, raw_audio, prompt):
        record = read_live_asr(self.folder, track, item["index"])
        if not isinstance(record, dict) or not isinstance(record.get("raw"), dict):
            return self._miss("missing")
        parts = key_parts(item, raw_audio, prompt, self.model_sig)
        if record.get("key") != key_of(parts):
            stored = record.get("parts") if isinstance(record.get("parts"), dict) else {}
            reason = next((why for name, why in PART_REASON if name in stored and stored[name] != parts[name]), "key")
            return self._miss(reason)
        raw = record["raw"]
        try:
            readable = valid_record(record, float(item["end"]) - float(item["start"]))
        except Exception:   # 檢查本身出錯也一樣：讀不懂就自己解
            readable = False
        if not readable:
            return self._miss("invalid")
        if not digest_ok(record):     # 文字或數值被改過、或舊格式沒有摘要：自己解，改過的字不會進逐字稿
            return self._miss("digest")
        segments = raw.get("segments") or []
        if record.get("needs_retry") or needs_retry(raw):
            return self._miss("needs_retry")
        if record.get("temperature") != [0.0] or any(float(s.get("temperature") or 0.0) != 0.0 for s in segments):
            return self._miss("temperature")
        self.stats["reused"] += 1
        return raw


SEGMENT_NUMBERS = {"start": (0.0, None), "end": (0.0, None), "temperature": (0.0, 1.0), "avg_logprob": (-1e6, 0.0),
                   "compression_ratio": (0.0, 1e6), "no_speech_prob": (0.0, 1.0)}


def _number(value, low, high):
    return (isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
            and (low is None or value >= low) and (high is None or value <= high))


def valid_record(record, seconds):
    """重用紀錄的型別、巢狀結構、數值範圍都對才算讀得懂（讀不懂就當沒命中）。seconds：這一塊多長。"""
    if not isinstance(record.get("needs_retry"), bool):
        return False
    temps = record.get("temperature")
    if not isinstance(temps, list) or not all(_number(t, 0.0, 1.0) for t in temps):
        return False
    raw = record["raw"]
    for key in ("text", "language"):
        if key in raw and not isinstance(raw[key], str):
            return False
    segments = raw.get("segments")
    if not isinstance(segments, list):
        return False
    limit = seconds + 1.0
    for seg in segments:
        if not isinstance(seg, dict) or not isinstance(seg.get("text"), str):
            return False
        for key, (low, high) in SEGMENT_NUMBERS.items():
            if key in ("start", "end"):
                if not _number(seg.get(key), 0.0, limit):
                    return False
            elif key in seg and not _number(seg[key], low, high):
                return False
        if seg["end"] < seg["start"]:
            return False
        for key in ("id", "seek"):
            if key in seg and not (isinstance(seg[key], int) and not isinstance(seg[key], bool)):
                return False
        tokens = seg.get("tokens", [])
        if not isinstance(tokens, list) or not all(isinstance(t, int) and not isinstance(t, bool) for t in tokens):
            return False
        if any(k not in SEGMENT_KEYS for k in seg) or ("words" in seg and seg["words"] is not None and not isinstance(seg["words"], list)):
            return False
    return True


SEGMENT_KEYS = frozenset(("id", "seek", "start", "end", "text", "tokens", "temperature", "avg_logprob", "compression_ratio",
                          "no_speech_prob", "words"))


# ---------------------------------------------------------------- live/asr

def live_dir(folder):
    return Path(folder) / "live"


def ensure_live_dir(folder, *sub):
    """建 `<場次>/live/`（與子資料夾），權限 0700。場次資料夾本身不存在就丟錯，不會替它建出來。"""
    path = live_dir(folder)
    for level in [path] + [path.joinpath(*sub[:i + 1]) for i in range(len(sub))]:
        level.mkdir(mode=LIVE_DIR_MODE, exist_ok=True)
        if level.stat().st_mode & 0o777 != LIVE_DIR_MODE:
            level.chmod(LIVE_DIR_MODE)
    return path.joinpath(*sub) if sub else path


def asr_path(folder, stem, index):
    return live_dir(folder) / "asr" / f"{stem}-{int(index):04d}.json"


def write_private(path, data):
    """原子寫入（先寫暫存再換名），權限 0600。寫不進去就丟 OSError，不留暫存檔。"""
    path = Path(path)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    raw = (json.dumps(data, ensure_ascii=False) + "\n").encode("utf-8")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, LIVE_FILE_MODE)
        try:
            view = memoryview(raw)
            while view:
                n = os.write(fd, view)
                view = view[n:]
        finally:
            os.close(fd)
        os.replace(tmp, path)
    except OSError:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise


DIGEST_FIELDS = ("version", "key", "parts", "needs_retry", "temperature", "raw")   # 會被重用或拿來判斷能不能重用的欄位


def record_digest(record):
    """重用紀錄的內容摘要：涵蓋 DIGEST_FIELDS 每一項（含每個片段的文字與數值）。讀回來對不上就當沒命中。
    這是防「檔案被改過、半截、被別的程式寫壞」的檢查，不是防有心人：會改檔又會算摘要的人照樣能做出對得上的檔。"""
    body = {name: record.get(name) for name in DIGEST_FIELDS}
    return hashlib.sha256(json.dumps(body, sort_keys=True, ensure_ascii=False, allow_nan=False).encode("utf-8")).hexdigest()


def digest_ok(record):
    try:
        return isinstance(record.get("digest"), str) and record["digest"] == record_digest(record)
    except (TypeError, ValueError):   # NaN、無法序列化：一律對不上
        return False


def write_live_asr(folder, stem, index, record):
    ensure_live_dir(folder, "asr")
    data = {"version": LIVE_ASR_VERSION, **record}
    data["digest"] = record_digest(data)
    write_private(asr_path(folder, stem, index), data)


def read_live_asr(folder, stem, index):
    try:
        data = json.loads(asr_path(folder, stem, index).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict) or data.get("version") != LIVE_ASR_VERSION:
        return None
    return data
