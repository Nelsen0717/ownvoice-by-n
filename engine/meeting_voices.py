"""會議裡「這是誰的聲音」：用分人工具算出的聲音特徵，認出錄音的人自己、以及使用者記住過的人。全本機。

聲音特徵是什麼
- 分人工具（FluidAudio）每一段說話都附一組 256 個數字（embedding），同一個說話人各段的數字相同，等於那一群的中心。
  我們把它正規化成長度 1，兩個人像不像就是兩組數字的餘弦相似度（1＝完全一樣，0＝無關）。
- 這組數字只能拿來比對，聽不回原本的聲音，也看不出講了什麼；但它仍是可以認出一個人的資料，所以：
  - 每一場各群的特徵只存在那一場的資料夾（diarization/<軌道>.voices.json），刪掉那一場就一起刪。
  - 「自己」的特徵從自己的口述錄音算，存在資料目錄 voiceprints/self.json。
  - 別人的特徵只有使用者明確選了「記住這個人」才存，在資料目錄 voiceprints/people.json；可以忘記（刪掉）。
  - 都不寫進 speakers.json、process.json、任何診斷檔，也不印到輸出。

比對規則（門檻怎麼定的見 docs/MEETING.md「認出是誰」）
- 只比講了至少 MIN_CLUSTER_SECONDS 秒的群（太短的特徵不穩）。
- 第一名的相似度至少 MATCH_MIN，而且比第二名（另一位已知的人）高出至少 MATCH_MARGIN 才算認出。
  「第二名」不算同一個人的另一筆：同一個身分（自己、或同名的人）只算最高的那筆。
  名字不同的兩位就是兩個人，就算聲音很像也照樣互相比：分不出高下就不標，只給「可能是 A 或 B」的建議。
- 同一條聲音裡兩群都認成同一個人，就合併成同一個說話人（「同一個人被拆成兩個」也這樣收掉）；
  但次要的那一群還要跟主要那群彼此像（≥ MERGE_MUTUAL）、音高差不超過 MERGE_PITCH_SEMITONES，才合併，否則只當另一位不知道是誰的人。
"""
import contextlib
import json
import math
import os
import re
import time
import uuid
import wave
from datetime import datetime, timezone
from pathlib import Path

VOICE_VERSION = 1
FOLDER = "voiceprints"
SELF_NAME = "self.json"
PEOPLE_NAME = "people.json"

# 門檻（2026-11-22 量測，見 docs/MEETING.md）
MATCH_MIN = 0.72          # 第一名至少這麼像
MATCH_MARGIN = 0.15       # 而且比第二名高出這麼多
MIN_CLUSTER_SECONDS = 4.0  # 講不到這麼久的群不比對
PITCH_GUARD_SEMITONES = 6.0  # 音高差這麼多（約一男一女）就不算同一個人，不管特徵多像
MERGE_MUTUAL = 0.70       # 同一人被拆成兩群：兩群彼此至少這麼像才合併
MERGE_PITCH_SEMITONES = 3.0  # 而且音高差不超過這麼多（開發者口述 90% 落在 3.2 個半音內）

# 自己的聲音特徵從口述錄音建立
SELF_CLIP_MIN_S = 8.0
SELF_CLIP_MAX_S = 240.0
SELF_MAX_CLIPS = 12
SELF_MIN_CLIPS = 3
SELF_OUTLIER = 0.6        # 跟其他口述平均差太遠的那一段（可能是別人的聲音、背景影片）不算
SELF_MAX_AGE_DAYS = 30    # 超過這麼久、而且之後又有新的口述，就重建
SELF_BUILD_BUDGET_S = 120.0
SELF_MIN_AGREE = 0.75     # 用得上的口述裡，至少這個比例要彼此一致（同一個聲音），不然不建
SELF_MIN_DAYS = 2         # 一致的那些口述至少來自這麼多個不同的日子


def unit(vector):
    n = math.sqrt(sum(float(x) * float(x) for x in vector)) or 1.0
    return [float(x) / n for x in vector]


def cosine(a, b):
    if not a or not b or len(a) != len(b):
        return 0.0
    return sum(x * y for x, y in zip(unit(a), unit(b)))


def combine(items):
    """[(vector, 秒數)] → (加權平均後正規化的向量, 總秒數)；沒有就 (None, 0)。"""
    acc, total = None, 0.0
    for vec, weight in items:
        if not vec:
            continue
        w = max(0.0, float(weight or 0.0)) or 1e-6
        v = unit(vec)
        acc = [w * x for x in v] if acc is None else [a + w * x for a, x in zip(acc, v)]
        total += max(0.0, float(weight or 0.0))
    return (unit(acc), round(total, 2)) if acc else (None, 0.0)


def clusters_from_raw(data):
    """分人工具的原始 JSON → {speakerId: {"vector", "seconds"}}。讀不懂的段略過。"""
    out = {}
    if not isinstance(data, dict):
        return out
    for s in data.get("segments") or []:
        try:
            who = str(s["speakerId"])
            a, b = float(s["startTimeSeconds"]), float(s["endTimeSeconds"])
            emb = s.get("embedding")
        except (KeyError, TypeError, ValueError):
            continue
        if not who or b <= a or not isinstance(emb, list) or not emb:
            continue
        try:
            emb = [float(x) for x in emb]
        except (TypeError, ValueError):
            continue
        out.setdefault(who, []).append((emb, b - a))
    return {k: dict(zip(("vector", "seconds"), combine(v))) for k, v in out.items()}


def regroup(voices, rename):
    """短錄音拆細後的子群：舊編號 → 新編號，同一個新編號的特徵加權合併。"""
    groups = {}
    for old, v in (voices or {}).items():
        new = rename.get(old)
        if new is None or not v.get("vector"):
            continue
        groups.setdefault(new, []).append((v["vector"], v.get("seconds", 0.0)))
    return {k: dict(zip(("vector", "seconds"), combine(items))) for k, items in groups.items()}


# ---------------------------------------------------------------- 檔案

def _private_write(path, data):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    try:
        os.chmod(path.parent, 0o700)
    except OSError:
        pass
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    try:
        with open(tmp, "w", encoding="utf-8") as handle:
            handle.write(json.dumps(data, ensure_ascii=False))
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):   # 換不過去（目標是資料夾、磁碟滿）：暫存檔不留
            tmp.unlink()
        raise


def _read(path):
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def write_session_voices(path, key, voices):
    """一場、一條聲音的各群特徵（跟分人快取同一把鑰匙）。"""
    _private_write(path, {"version": VOICE_VERSION, "key": key,
                          "voices": {k: {"vector": [round(x, 6) for x in v["vector"]], "seconds": v.get("seconds", 0.0),
                                         "pitch_hz": v.get("pitch_hz")}
                                     for k, v in (voices or {}).items() if v.get("vector")}})


def read_session_voices(path, key=None):
    data = _read(path)
    if not data or data.get("version") != VOICE_VERSION or (key is not None and data.get("key") != key):
        return {}
    out = {}
    for k, v in (data.get("voices") or {}).items():
        if isinstance(v, dict) and isinstance(v.get("vector"), list) and v["vector"]:
            out[str(k)] = {"vector": v["vector"], "seconds": float(v.get("seconds") or 0.0), "pitch_hz": v.get("pitch_hz")}
    return out


def voiceprint_dir(data_dir):
    return Path(data_dir).expanduser() / FOLDER


# ---------------------------------------------------------------- 自己的聲音

def wav_seconds(path):
    try:
        with wave.open(str(path)) as w:
            return w.getnframes() / float(w.getframerate() or 1)
    except (OSError, wave.Error, EOFError):
        return 0.0


def pick_clips(recordings, limit=SELF_MAX_CLIPS):
    """口述錄音裡挑長度合適的，依時間平均分散取最多 limit 個（包含最新的一個）。"""
    pool = []
    for p in sorted(Path(recordings).rglob("*.wav")) if Path(recordings).is_dir() else []:
        if p.name.startswith(("_", ".")):
            continue
        sec = wav_seconds(p)
        if SELF_CLIP_MIN_S <= sec <= SELF_CLIP_MAX_S:
            try:
                pool.append((p.stat().st_mtime, p, sec))
            except OSError:
                continue
    pool.sort()
    if len(pool) <= limit:
        return [(p, s) for _, p, s in pool]
    idx = sorted({round(i * (len(pool) - 1) / (limit - 1)) for i in range(limit)})
    return [(pool[i][1], pool[i][2]) for i in idx]


def newest_recording(recordings):
    newest = 0.0
    if Path(recordings).is_dir():
        for p in Path(recordings).rglob("*.wav"):
            try:
                newest = max(newest, p.stat().st_mtime)
            except OSError:
                pass
    return newest


def _day_of(wav):
    try:
        return time.strftime("%Y-%m-%d", time.localtime(Path(wav).stat().st_mtime))
    except (OSError, TypeError, ValueError):
        return None


def build_self_print(clips, voices_of, budget_s=SELF_BUILD_BUDGET_S):
    """clips：[(wav, 秒數)]；voices_of(wav, 秒數) → {群: {"vector","seconds"}}。
    每段口述取講最久的那一群（至少占六成）。再找彼此最一致的一組：以每一段當中心、算有幾段跟它像（≥ SELF_OUTLIER），
    取最多的那組；這組要占用得上的 SELF_MIN_AGREE 以上、來自至少 SELF_MIN_DAYS 個不同日子，才建。
    （挑到的口述如果過半是同一位別人、或混了好幾個人，這裡就不建，不會把別人當成自己。）
    回傳 (向量, 資訊) 或 (None, 資訊)；資訊只有數字與原因代碼。"""
    started = time.monotonic()
    per_clip = []
    tried = 0
    for wav, seconds in clips:
        if time.monotonic() - started > budget_s:
            break
        tried += 1
        try:
            voices = voices_of(wav, seconds) or {}
        except Exception:
            continue
        total = sum(float(v.get("seconds") or 0.0) for v in voices.values())
        if not voices or total <= 0:
            continue
        top = max(voices.values(), key=lambda v: float(v.get("seconds") or 0.0))
        if top.get("vector") and float(top.get("seconds") or 0.0) >= 0.6 * total:
            per_clip.append((top["vector"], float(top["seconds"]), top.get("pitch_hz"), _day_of(wav)))
    info = {"clips_tried": tried, "clips_usable": len(per_clip), "clips_used": 0, "dropped": 0}
    if len(per_clip) < SELF_MIN_CLIPS:
        return None, {**info, "reason": "too_few_clips"}
    best = []
    for anchor in per_clip:
        group = [row for row in per_clip if cosine(row[0], anchor[0]) >= SELF_OUTLIER]
        if len(group) > len(best):
            best = group
    center, _ = combine([(v, sec) for v, sec, _, _ in best])
    kept = [row for row in per_clip if cosine(row[0], center) >= SELF_OUTLIER]
    days = {d for *_, d in kept if d}
    info.update(dropped=len(per_clip) - len(kept), agree=round(len(kept) / len(per_clip), 2), days=len(days))
    if len(kept) < SELF_MIN_CLIPS or len(kept) < SELF_MIN_AGREE * len(per_clip):
        return None, {**info, "reason": "inconsistent"}
    if any(d for *_, d in per_clip) and len(days) < SELF_MIN_DAYS:
        return None, {**info, "reason": "single_day"}
    center, seconds = combine([(v, sec) for v, sec, _, _ in kept])
    pitches = sorted(p for _, _, p, _ in kept if isinstance(p, (int, float)) and p > 0)
    info.update(clips_used=len(kept), seconds=round(seconds, 1),
                pitch_hz=round(pitches[len(pitches) // 2], 1) if pitches else None)
    return center, info


def load_self(data_dir):
    data = _read(voiceprint_dir(data_dir) / SELF_NAME)
    if not data or data.get("version") != VOICE_VERSION or not isinstance(data.get("vector"), list):
        return None
    return data


def load_self_status(data_dir):
    """上一次建立自己的特徵的結果（成功或沒建成的原因，只有數字）。"""
    return _read(voiceprint_dir(data_dir) / SELF_NAME) or {}


def self_is_stale(data, recordings, tool_key, now=None, attempt=None):
    if not data:
        if attempt and attempt.get("tool") == tool_key:
            # 上次沒建成：之後又有新的口述才再試，不要每一場都重跑一次
            return newest_recording(recordings) > float(attempt.get("built_ts") or 0)
        return True
    if data.get("tool") != tool_key:
        return True
    now = now or time.time()
    built = float(data.get("built_ts") or 0)
    return now - built > SELF_MAX_AGE_DAYS * 86400 and newest_recording(recordings) > built


def _self_row(data):
    return {"vector": data["vector"], "pitch_hz": data.get("pitch_hz")} if data else None


def ensure_self(data_dir, voices_of, tool_key, recordings=None, progress=lambda m: None):
    """回傳自己的聲音特徵 {"vector","pitch_hz"}；沒有口述錄音、建不起來就回 None，不丟例外。"""
    recordings = Path(recordings) if recordings else Path(data_dir).expanduser() / "recordings"
    data = load_self(data_dir)
    attempt = None if data else load_self_status(data_dir)
    if not self_is_stale(data, recordings, tool_key, attempt=attempt):
        return _self_row(data)
    clips = pick_clips(recordings)
    if len(clips) < SELF_MIN_CLIPS:
        return _self_row(data)
    progress(f"[認人] 從 {len(clips)} 段口述錄音建立自己的聲音特徵")
    vector, info = build_self_print(clips, voices_of)
    if vector is None:
        progress(f"[認人] 自己的聲音特徵沒建成（{info.get('reason')}）")
        # 只在還沒有 self.json 時留一筆「沒建成」；檔案在但讀不懂（壞掉、別的版本）不蓋掉它
        if data is None and ((attempt or {}).get("status") == "not_built" or not (voiceprint_dir(data_dir) / SELF_NAME).exists()):
            try:   # 只留數字與原因，下次有新的口述才再試
                _private_write(voiceprint_dir(data_dir) / SELF_NAME, {"version": VOICE_VERSION, "tool": tool_key, "built_ts": time.time(),
                                                                     "status": "not_built", **{k: v for k, v in info.items() if isinstance(v, (int, float, str))}})
            except OSError:
                pass
        return _self_row(data)
    row = {"version": VOICE_VERSION, "tool": tool_key, "built": datetime.now(timezone.utc).isoformat(timespec="seconds"),
           "built_ts": time.time(), "clips": info["clips_used"], "seconds": info.get("seconds"), "pitch_hz": info.get("pitch_hz"),
           "vector": [round(x, 6) for x in vector]}
    try:
        _private_write(voiceprint_dir(data_dir) / SELF_NAME, row)
    except OSError:
        pass
    progress(f"[認人] 自己的聲音特徵建好了：用了 {info['clips_used']} 段")
    return _self_row(row)


# ---------------------------------------------------------------- 記住的人

def _num(x):
    try:
        x = float(x)
    except (TypeError, ValueError):
        return None
    return x if math.isfinite(x) and x > 0 else None


def _usable_row(row):
    """一筆記住的人能不能用（壞掉的那筆回 None）；能用就回補好欄位的一份。"""
    if not isinstance(row, dict) or not isinstance(row.get("name"), str) or not row["name"].strip():
        return None
    vec = row.get("vector")
    if not isinstance(vec, list) or not vec:
        return None
    try:
        vec = [float(x) for x in vec]
    except (TypeError, ValueError):
        return None
    if not all(math.isfinite(x) for x in vec):
        return None
    row = dict(row, vector=vec, pitch_hz=_num(row.get("pitch_hz")), seconds=_num(row.get("seconds")) or 0.0,
               sources=[x for x in row.get("sources") or [] if isinstance(x, str)] if isinstance(row.get("sources"), list) else [],
               me=row.get("me") is True)
    if not isinstance(row.get("id"), str) or not row["id"]:
        row["id"] = "n" + uuid.uuid5(uuid.NAMESPACE_OID, row["name"].strip().casefold()).hex[:7]
    return row


def load_people(data_dir):
    """記住的人。檔案被手改壞的那幾筆略過（不讓整個認人停掉）；缺的欄位補上安全的值。"""
    data = _read(voiceprint_dir(data_dir) / PEOPLE_NAME)
    if not data or data.get("version") != VOICE_VERSION:
        return []
    rows = data.get("people") if isinstance(data.get("people"), list) else []
    return [r for r in (_usable_row(x) for x in rows) if r is not None]


class PeopleFileError(ValueError):
    """people.json 在、但讀不懂（壞掉、不是這一版、被換成資料夾）：不能寫，免得把記住的人整份蓋掉。"""


def check_people_file(data_dir):
    """要寫 people.json 之前：檔案不在可以；在的話要讀得到、是完整的 JSON 物件、是這一版的格式。回傳原本的內容（沒有就 None）。"""
    path = voiceprint_dir(data_dir) / PEOPLE_NAME
    if not path.exists() and not path.is_symlink():
        return None
    try:
        data = json.loads(path.read_bytes().decode("utf-8"))
    except OSError as exc:
        raise PeopleFileError(f"記住的人的檔案 {PEOPLE_NAME} 讀不到（{type(exc).__name__}）") from exc
    except ValueError as exc:
        raise PeopleFileError(f"記住的人的檔案 {PEOPLE_NAME} 壞了（不是完整的 JSON）") from exc
    if not isinstance(data, dict) or (data.get("people") is not None and not isinstance(data.get("people"), list)):
        raise PeopleFileError(f"記住的人的檔案 {PEOPLE_NAME} 壞了（內容不對）")
    if data.get("version") != VOICE_VERSION:
        raise PeopleFileError(f"記住的人的檔案 {PEOPLE_NAME} 是別的版本（{data.get('version')}），這一版不能改它")
    return data


def _save_people(data_dir, people):
    """寫回記住的人。原本的檔讀不懂就不寫（丟 PeopleFileError）；原本檔裡讀不懂的那幾筆原樣留著，不因為改別人就被清掉。"""
    data = check_people_file(data_dir)
    kept = [row for row in (data or {}).get("people") or [] if _usable_row(row) is None]
    # 傳進來的若是原始的整份（rename_person 會這樣做），裡面讀不懂的那幾筆先拿掉，再從原檔補回一份：不多不少
    usable = [row for row in people if _usable_row(row) is not None]
    _private_write(voiceprint_dir(data_dir) / PEOPLE_NAME, {"version": VOICE_VERSION, "people": usable + kept})


# ---------------------------------------------------------------- 含聲音特徵的退回快照只留 24 小時（2026-11-23）
#
# voiceprints/undo/people/<時間>.json（人物頁的改名、忘記）與 voiceprints/undo/<場次>-<時間>.json（會議頁記住聲音那一步）
# 存著「動作之前的 people.json」，也就是名字與聲音特徵。忘記一個人之後，他的特徵只在這裡多留 24 小時（這段時間可以找回），
# 之後任何一個會議或人物指令執行時順手刪掉。

VOICE_UNDO_MAX_AGE_S = 24 * 3600
EXPIRED_NAME = "expired.json"
STAMP = re.compile(r"(\d{16,20})\.json$")


def _snapshot_time(path):
    """快照的時間：檔名裡的時間與檔案修改時間取比較早的那個（任一個過期就算過期）。"""
    times = []
    with contextlib.suppress(OSError):
        times.append(path.stat().st_mtime)
    m = STAMP.search(path.name)
    if m:
        times.append(int(m.group(1)) / 1e9)
    return min(times) if times else None


def prune_voice_snapshots(data_dir, now=None, max_age=VOICE_UNDO_MAX_AGE_S):
    """刪掉超過 24 小時、含聲音特徵的退回快照。回傳刪了幾份。資料夾不在、唯讀、刪不掉都不報錯（只看的指令也會呼叫）。"""
    now = time.time() if now is None else now
    root = voiceprint_dir(data_dir) / "undo"
    removed = 0
    expired_people = []
    for folder in (root / "people", root):
        try:
            paths = [p for p in folder.iterdir() if p.suffix == ".json" and p.name != EXPIRED_NAME and p.is_file() and not p.is_symlink()]
        except OSError:
            continue
        for path in paths:
            at = _snapshot_time(path)
            if at is None or now - at <= max_age:
                continue
            try:
                path.unlink()
            except OSError:
                continue
            removed += 1
            if folder.name == "people":
                expired_people.append(at)
    if expired_people:
        # 人物頁的退回：留一個沒有名字、沒有特徵的記號，undo-person 才講得出「那一步過期清掉了」
        with contextlib.suppress(OSError):
            _private_write(root / "people" / EXPIRED_NAME, {"version": 1, "expired_at": round(now, 1), "latest": round(max(expired_people), 1)})
    return removed


def _same_name(a, b):
    return (a or "").strip().casefold() == (b or "").strip().casefold()


def remember(data_dir, name, vector, seconds, source="", pitch_hz=None, me=False, person_id=None):
    """記住一個人。不會讓同一組聲音存成兩筆：
    - 同名的人已經記過，或 person_id 指到的那一筆（這一場本來就是靠那筆認出來的）→ 更新那一筆（改名字、特徵依秒數加權併進去，最多算 600 秒）。
    - 名字不同、聲音很像的兩個人（兄弟、雙胞胎）：兩筆都留，絕不靜默合併或改名；之後比對分不出是誰，就只給建議。
    - me=True：這是錄音的人自己。只存成一筆「我」（取代舊的「我」那筆），比對時跟自己的特徵算同一個人。
    回傳 (id, 是不是新的一筆)。名字是空的丟 ValueError。"""
    if not isinstance(name, str) or not name.strip():
        raise ValueError("要記住一個人需要名字")
    if not vector:
        raise ValueError("沒有聲音特徵")
    name = name.strip()
    pitch_hz = _num(pitch_hz)
    check_people_file(data_dir)   # 原本的檔讀不懂：不記，免得蓋掉
    people = load_people(data_dir)
    target = None
    if me:
        target = next((row for row in people if row.get("me")), None)
    if target is None and person_id:
        target = next((row for row in people if row["id"] == person_id), None)
    if target is None:
        target = next((row for row in people if _same_name(row["name"], name) and row.get("me") == bool(me)), None)
    now = datetime.now(timezone.utc).isoformat(timespec="seconds")
    if target is not None:
        old_s = min(600.0, float(target.get("seconds") or 0.0))
        merged, total = combine([(target["vector"], old_s), (vector, seconds)])
        target.update(name=name, vector=[round(x, 6) for x in merged], seconds=round(min(600.0, total), 1), updated=now, me=bool(me) or target.get("me"))
        if pitch_hz:
            target["pitch_hz"] = round(pitch_hz, 1) if not target.get("pitch_hz") else round(math.sqrt(target["pitch_hz"] * pitch_hz), 1)
        target["sources"] = (target.get("sources") or []) + [source]
        # 同名的其他筆（舊檔裡的重複）一起收掉
        people = [row for row in people if row is target or not (_same_name(row["name"], name) and row.get("me") == target.get("me"))]
        _save_people(data_dir, people)
        return target["id"], False
    pid = uuid.uuid4().hex[:8]
    people.append({"id": pid, "name": name, "vector": [round(x, 6) for x in unit(vector)], "seconds": round(float(seconds or 0.0), 1),
                   "pitch_hz": round(pitch_hz, 1) if pitch_hz else None, "me": bool(me), "added": now, "sources": [source]})
    _save_people(data_dir, people)
    return pid, True


def people_bytes(data_dir):
    """people.json 原本的位元組（沒有就 None）：退回時原封不動放回去。"""
    try:
        return (voiceprint_dir(data_dir) / PEOPLE_NAME).read_bytes()
    except OSError:
        return None


def restore_people_bytes(data_dir, raw):
    path = voiceprint_dir(data_dir) / PEOPLE_NAME
    if raw is None:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = path.with_name(f"{path.name}.{os.getpid()}.tmp")
    try:
        with open(tmp, "wb") as handle:
            handle.write(raw)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        with contextlib.suppress(OSError):
            tmp.unlink()
        raise


def my_remembered_name(data_dir):
    """使用者在某一場把「我」改名並記住時存的名字（沒設「我的名字」時用）。"""
    row = next((p for p in load_people(data_dir) if p.get("me")), None)
    return row["name"] if row else None


def forget(data_dir, name):
    """忘記這個名字的人（刪掉存的特徵）。回傳刪掉幾筆。"""
    people = load_people(data_dir)
    kept = [p for p in people if not (_same_name(p["name"], name) or p.get("id") == name)]
    removed = len(people) - len(kept)
    if removed:
        _save_people(data_dir, kept)
    return removed


def list_people(data_dir):
    return [{"id": p.get("id"), "name": p["name"], "seconds": p.get("seconds"), "added": p.get("added"), "me": p.get("me", False)}
            for p in load_people(data_dir)]


# ---------------------------------------------------------------- 比對

def semitones(a, b):
    a, b = _num(a), _num(b)
    return abs(12 * math.log2(a / b)) if a and b else 0.0


def match(clusters, known, min_score=MATCH_MIN, margin=MATCH_MARGIN, min_seconds=MIN_CLUSTER_SECONDS, ambiguous=None):
    """clusters：{群: {"vector","seconds","pitch_hz"}}；known：[{"key","name","is_me","vector","pitch_hz"}]。
    同一個 key（或同一個名字）的幾筆算同一個身分。回傳 {群: {"key","name","is_me","score","second"}}，只列認得出來的群。
    ambiguous（dict）：有給的話，像好幾位、分不出高下的群記在這裡 {群: [名字…]}（給「可能是 A 或 B」的建議，不自動標）。"""
    out = {}
    known = [k for k in known or [] if k.get("vector")]
    if not known:
        return out
    for cid, c in (clusters or {}).items():
        if not c.get("vector") or float(c.get("seconds") or 0.0) < min_seconds:
            continue
        scores = sorted(((cosine(c["vector"], k["vector"]), i) for i, k in enumerate(known)), reverse=True)
        best, bi = scores[0]
        top = known[bi]
        def same(k):
            return k["key"] == top["key"] or (not k.get("is_me") and not top.get("is_me") and _same_name(k.get("name"), top.get("name")))
        rivals = [(sc, i) for sc, i in scores[1:] if not same(known[i])]
        second = rivals[0][0] if rivals else None
        if semitones(c.get("pitch_hz"), top.get("pitch_hz")) >= PITCH_GUARD_SEMITONES:
            continue
        if best >= min_score and second is not None and best - second < margin and ambiguous is not None:
            names = [top.get("name")]
            for sc, i in rivals:
                if sc >= min_score and best - sc < margin and semitones(c.get("pitch_hz"), known[i].get("pitch_hz")) < PITCH_GUARD_SEMITONES:
                    if not any(_same_name(known[i].get("name"), n) for n in names):
                        names.append(known[i].get("name"))
            names = [n for n in names if n]
            if len(names) > 1:
                ambiguous[cid] = names
        if best >= min_score and (second is None or best - second >= margin):
            out[cid] = {"key": top["key"], "name": top.get("name"), "is_me": bool(top.get("is_me")),
                        "score": round(best, 3), "second": None if second is None else round(second, 3)}
    return out


class Voices:
    """整理行程用的認人：知道資料目錄、我的名字、怎麼算一段錄音的特徵。

    voices_of(wav, 秒數) → {群: {"vector","seconds"}}：用來從口述錄音建立自己的特徵（整理行程裡才跑，不在口述引擎）。"""

    def __init__(self, data_dir, my_name=None, voices_of=None, tool_key=None, recognize=True, recordings=None, progress=lambda m: None):
        """recognize=False：不比對任何聲音（個人設定可以關掉），只用「我的名字」。"""
        self.data_dir = Path(data_dir).expanduser()
        self.my_name = (my_name or "").strip() or None
        self.voices_of = voices_of
        self.tool_key = tool_key
        self.enabled = recognize
        self.recordings = recordings
        self.progress = progress
        self._self = None
        self._self_loaded = False

    def self_vector(self):
        if not self._self_loaded:
            self._self_loaded = True
            if self.enabled and self.voices_of is not None:
                try:
                    self._self = ensure_self(self.data_dir, self.voices_of, self.tool_key, self.recordings, self.progress)
                except Exception as exc:
                    self.progress(f"[認人] 自己的聲音特徵讀不到：{type(exc).__name__}")
                    self._self = None
        return self._self

    def known(self, include_self):
        if not self.enabled:
            return []
        rows = []
        if include_self:
            me = self.self_vector()
            if me and me.get("vector"):
                rows.append({"key": "self", "name": self.display_me(), "is_me": True, "vector": me["vector"], "pitch_hz": me.get("pitch_hz")})
        try:
            people = load_people(self.data_dir)
        except Exception as exc:
            self.progress(f"[認人] 記住的人讀不到：{type(exc).__name__}")
            people = []
        first_id = {}
        for p in people:   # 舊檔裡同一個名字存了好幾筆：算同一個人（用第一筆的編號）
            first_id.setdefault(p["name"].strip().casefold(), p["id"])
        for p in people:
            is_me = p.get("me") or (bool(self.my_name) and _same_name(p["name"], self.my_name))
            if is_me and not include_self:
                continue
            rows.append({"key": "self" if is_me else f"person:{first_id[p['name'].strip().casefold()]}", "name": self.display_me() if is_me else p["name"],
                         "is_me": bool(is_me), "vector": p["vector"], "pitch_hz": p.get("pitch_hz")})
        return rows

    def display_me(self):
        """記錄上「我」顯示的名字：設定的「我的名字」，沒設就用使用者在某一場把「我」記住時給的名字。"""
        if self.my_name:
            return self.my_name
        try:
            return my_remembered_name(self.data_dir)
        except Exception:
            return None

    def identify(self, clusters, include_self, ambiguous=None):
        try:
            return match(clusters, self.known(include_self), ambiguous=ambiguous)
        except Exception as exc:
            self.progress(f"[認人] 比對失敗：{type(exc).__name__}")
            return {}
