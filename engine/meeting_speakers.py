"""會議分人：把「誰在說話」掛到逐字稿每一句。全本機、斷網可跑。

做法
- 分人工具是 FluidAudio（Apache-2.0）的命令列 `fluidaudiocli process <wav> --mode offline`，
  模型是 FluidAudio 轉成 Core ML 的 pyannote community-1（CC-BY-4.0），放在
  ~/Library/Application Support/FluidAudio/Models/speaker-diarization。工具與模型都只讀本機檔案。
- 不告訴工具人數（實測告訴人數反而更差）。
- 分群設定（2026-11-21，SETTINGS_VERSION 2）：VBx 的 Fb 用 0.3（工具預設 0.8）。Fb 是「說話人越少越好」的拉力，
  拉力固定、證據隨錄音變短而變少，一兩分鐘的錄音裡講得少的人會被併掉（0.9.9 第一場兩人對話被分成一人）。
  10 分鐘內的錄音再用 Fb 0.2 跑一次：0.3 併成一人、0.2 拆開的那幾群，只有音高差 4 個半音以上（例如一男一女）、
  每一部分至少 5 秒才採用拆開；同一個人的獨白音高差不了那麼多，所以不會被拆成兩個人。
- 每一句（辨識出來的一個片段）掛「時間重疊最多」的說話人；完全沒重疊就掛時間上最近的那一段。

軌道規則
- 電腦聲音那條有說話內容（線上會議）：麥克風一律是「我」，電腦聲音分出「說話者 1、2…」。
- 沒有電腦聲音（面對面、演講）：麥克風分人，一律標「說話者 1、2…」，不假設誰是錄音的人；
  資料檔留 `me` 欄位，之後可以指定哪一位是我。

分人做不成（工具或模型不在、執行失敗、逾時）一律不丟例外：回傳 status 與一句白話原因，
會後整理照舊產出沒有說話人的記錄。

認人（meeting_voices.py）
- 每一群的聲音特徵另外存在 diarization/<軌道>.voices.json（只在該場資料夾），用來認出錄音的人自己、
  使用者記住過的人，以及之後「記住這個人」。同一條聲音裡兩群認成同一個人就合併。
- 面對面（只分麥克風）才比對「自己」；線上會議的麥克風本來就是自己，電腦聲音那條只比對記住過的人。

資料檔 speakers.json（該場資料夾）：每句的時間、軌道、說話人編號、每位的名字與名字從哪來，以及回音去重要用的空欄位。
不放聲音特徵。
工作檔 diarization/<軌道>.json：分人工具的結果（不含聲紋向量），錄音沒變就重用。
"""
import json
import math
import os
import re
import subprocess
import time
from pathlib import Path

import meeting_voices

ENGINE = Path(__file__).resolve().parent
TOOL_NAME = "FluidAudio"
TOOL_VERSION = "0.18.3"
TOOL_ENV = "OWNVOICE_DIARIZER"
MODELS_ENV = "OWNVOICE_DIARIZER_MODELS"
MODEL_PARTS = ("Segmentation.mlmodelc", "Embedding.mlmodelc", "FBank.mlmodelc", "PldaRho.mlmodelc")
SPEECH_MIN_SECONDS = 5.0   # 電腦聲音那條至少要有這麼多秒的說話內容，才算線上會議
SPEECH_MIN_SEGMENTS = 2
DATA_VERSION = 1
SETTINGS_VERSION = 3          # 分群設定的版本：改了就不沿用舊的分人結果（3：多存每群的聲音特徵）
VBX_FB = "0.3"                # 主要設定
LOOSE_FB = "0.2"              # 短錄音的第二次（拆得比較細）
PITCH_SPLIT_MAX_SECONDS = 600.0
PITCH_SPLIT_SEMITONES = 4.0
PITCH_SPLIT_MIN_SECONDS = 5.0
ME = "me"
ME_LABEL = "我"
SPEAKER_WORD = "說話者"   # 記錄上沒名字的人：「說話者 1、2…」（2026-11-23 起；之前的場次存的是「說話人 N」，顯示時一律換成這個）
OLD_LABEL = re.compile(r"^說話人(\s*\d+)$")
NO_SPEECH_MARK = "noSpeechDetected"   # fluidaudiocli 在整條沒有說話時寫到 stderr 的字樣（0.18.3 實測）

REASONS = {
    "no_tool": "分人工具沒有裝在這台 Mac（重新建置原聲會附上）",
    "no_models": "分人模型不在這台 Mac",
    "failed": "分人工具執行失敗",
    "timeout": "分人超過時間沒做完，先略過",
    "no_speech": "錄音裡沒有可以分人的說話內容",
    "bad_output": "分人工具的結果讀不懂",
}


class DiarizeError(Exception):
    def __init__(self, code, detail=""):
        super().__init__(f"{code}: {detail}" if detail else code)
        self.code = code
        self.detail = detail


def reason_text(code):
    return "這場沒有分出說話者：" + REASONS.get(code, REASONS["failed"]) + "。"


# ---------------------------------------------------------------- 找工具與模型

def models_dir():
    override = os.environ.get(MODELS_ENV)
    if override:
        return Path(override)
    return Path.home() / "Library/Application Support/FluidAudio/Models/speaker-diarization"


def models_present(directory=None):
    d = Path(directory) if directory else models_dir()
    return all((d / part).exists() for part in MODEL_PARTS)


def find_tool():
    """App 會用 OWNVOICE_DIARIZER 告訴我們它附的那一份；沒有就找 repo 建置出來的。"""
    candidates = []
    if os.environ.get(TOOL_ENV):
        candidates.append(Path(os.environ[TOOL_ENV]))
    candidates.append(ENGINE.parent / ".build/diarizer/fluidaudiocli")
    for c in candidates:
        if c.is_file() and os.access(c, os.X_OK):
            return c
    return None


def tool_timeout(seconds):
    """實測 38 分鐘約 10 秒；給很寬的上限，避免卡住的工具拖住整場整理。"""
    return min(1800.0, max(120.0, 60.0 + 0.25 * float(seconds or 0)))


def tool_options(seconds=None):
    """給分人工具的分群參數（長短錄音都一樣；短錄音另外再跑一次 LOOSE_FB，見 FluidAudioRunner）。"""
    return ["--fb", VBX_FB]


def _median_pitch(pieces, sr):
    """pieces：幾段單聲道 float32；回傳有聲部分的基頻中位數（Hz，算不出來是 None）。"""
    import numpy as np
    n = int(0.04 * sr)
    lo, hi = int(sr / 400), int(sr / 70)
    frames = [seg[:len(seg) // n * n].reshape(-1, n) for seg in pieces if len(seg) >= n]
    if not frames:
        return None
    x = np.concatenate(frames) * np.hanning(n)
    x = x[np.sqrt((x ** 2).mean(axis=1)) >= 0.005]
    if len(x) < 10:
        return None
    spec = np.fft.rfft(x, 2 * n)
    ac = np.fft.irfft(spec * np.conj(spec))[:, :n]
    k = lo + np.argmax(ac[:, lo:hi], axis=1)
    voiced = ac[np.arange(len(x)), k] > 0.4 * ac[:, 0]
    if voiced.sum() < 10:
        return None
    return float(np.median(sr / k[voiced]))


def pitch_of(wav):
    """回傳 f(spans) → 這些時間段裡有聲部分的基頻中位數（Hz，算不出來是 None）。只量音高，不辨識內容。"""
    import soundfile as sf
    audio, sr = sf.read(str(wav), dtype="float32", always_2d=True)
    audio = audio.mean(axis=1)

    def f(spans):
        return _median_pitch([audio[max(0, int(a * sr)):max(0, int(b * sr))] for a, b in spans], sr)
    return f


def pitch_of_spans(wav, spans, limit_s=60.0):
    """只讀這些時間段（最多 limit_s 秒）量音高；長錄音不整條載入記憶體。"""
    import soundfile as sf
    pieces, used = [], 0.0
    with sf.SoundFile(str(wav)) as f:
        sr = f.samplerate
        for a, b in sorted(spans):
            if used >= limit_s:
                break
            b = min(b, a + (limit_s - used))
            if b <= a:
                continue
            f.seek(max(0, int(a * sr)))
            seg = f.read(max(0, int((b - a) * sr)), dtype="float32", always_2d=True).mean(axis=1)
            pieces.append(seg)
            used += b - a
    return _median_pitch(pieces, sr)


def add_pitch(voices, turns, wav):
    """每一群的特徵加上音高（量不出來就不加）。只在比對認人時用來排除男女聲搞混。"""
    for sid, v in (voices or {}).items():
        spans = [(t["start"], t["end"]) for t in turns if t["speaker"] == sid]
        try:
            hz = pitch_of_spans(wav, spans) if spans else None
        except Exception:
            hz = None
        if hz:
            v["pitch_hz"] = round(hz, 1)
    return voices


def pitch_split(strong, loose, pitch):
    """strong：主要設定的 turns；loose：拆得比較細的 turns；pitch(spans)→Hz。
    loose 每一群歸到跟它重疊最多的 strong 那一群；strong 的一群在 loose 被拆成幾群時，
    每一部分（至少 PITCH_SPLIT_MIN_SECONDS 秒才量）依音高分成幾個聲音：相鄰的差不到 PITCH_SPLIT_SEMITONES 算同一個，
    分得出兩個以上的聲音才拆，太短或量不出音高的部分併進講最久的那個聲音；分不出就照 strong。
    回傳 (turns, 資訊)。"""
    import math
    if not loose:
        return strong, {"checked": 0, "accepted": 0}

    def overlap(a, b):
        return max(0.0, min(a["end"], b["end"]) - max(a["start"], b["start"]))
    parent = {}
    for sid in sorted({t["speaker"] for t in loose}):
        score = {}
        for t in loose:
            if t["speaker"] == sid:
                for s in strong:
                    o = overlap(t, s)
                    if o > 0:
                        score[s["speaker"]] = score.get(s["speaker"], 0.0) + o
        parent[sid] = max(sorted(score), key=lambda k: score[k]) if score else None
    groups = {}
    for sid, p in parent.items():
        groups.setdefault(p, []).append(sid)
    rename, checked, accepted, notes = {}, 0, 0, []
    for p, sids in groups.items():
        if p is None or len(sids) == 1:
            for sid in sids:
                rename[sid] = p or sid
            continue
        checked += 1
        spans = {sid: [(t["start"], t["end"]) for t in loose if t["speaker"] == sid] for sid in sids}
        secs = {sid: sum(b - a for a, b in spans[sid]) for sid in sids}
        hz = {sid: pitch(spans[sid]) if secs[sid] >= PITCH_SPLIT_MIN_SECONDS else None for sid in sids}
        # 音高相近（差不到 PITCH_SPLIT_SEMITONES）的部分算同一個人；太短或量不出音高的併進最大的那一份
        good = sorted((sid for sid in sids if hz[sid]), key=lambda k: hz[k])
        voices = []
        for sid in good:
            if voices and abs(12 * math.log2(hz[sid] / hz[voices[-1][-1]])) < PITCH_SPLIT_SEMITONES:
                voices[-1].append(sid)
            else:
                voices.append([sid])
        far = len(voices) >= 2
        notes.append({"group": p, "parts": {sid: {"seconds": round(secs[sid], 1), "pitch_hz": round(hz[sid]) if hz[sid] else None} for sid in sids},
                      "split": far, "voices": len(voices)})
        if far:
            accepted += 1
            biggest = max(voices, key=lambda v: sum(secs[k] for k in v))
            for v in voices:
                for sid in v:
                    rename[sid] = f"{p}.{v[0]}"
            for sid in sids:
                rename.setdefault(sid, f"{p}.{biggest[0]}")
        else:
            for sid in sids:
                rename[sid] = p
    if not accepted:
        return strong, {"checked": checked, "accepted": 0, "groups": notes}
    return [{**t, "speaker": rename[t["speaker"]]} for t in loose], {"checked": checked, "accepted": accepted, "groups": notes, "rename": rename}


def parse_tool_output(data):
    """FluidAudio 的 JSON → [{"start","end","speaker"}]（依時間排序，不留聲紋向量）。"""
    if not isinstance(data, dict) or not isinstance(data.get("segments"), list):
        raise DiarizeError("bad_output", "沒有 segments")
    turns = []
    for s in data["segments"]:
        try:
            a, b, who = float(s["startTimeSeconds"]), float(s["endTimeSeconds"]), str(s["speakerId"])
        except (KeyError, TypeError, ValueError):
            continue
        if b > a and who:
            turns.append({"start": round(a, 3), "end": round(b, 3), "speaker": who})
    turns.sort(key=lambda t: (t["start"], t["end"]))
    return turns


class FluidAudioRunner:
    """真的跑 fluidaudiocli。可注入 tool／models 路徑（測試）。"""

    def __init__(self, tool=None, models=None):
        self.tool = Path(tool) if tool else find_tool()
        self.models = Path(models) if models else models_dir()

    def describe(self):
        return {"name": TOOL_NAME, "version": TOOL_VERSION, "mode": "offline", "tool": str(self.tool) if self.tool else None,
                "options": tool_options(), "settings": SETTINGS_VERSION}

    def __call__(self, wav, workdir, track, seconds):
        if not self.tool:
            raise DiarizeError("no_tool")
        if not models_present(self.models):
            raise DiarizeError("no_models", str(self.models))
        started = time.monotonic()
        turns, voices = self._run(wav, workdir, track, seconds, tool_options(seconds))
        out = {"turns": turns, "voices": voices}
        if float(seconds or 0) <= PITCH_SPLIT_MAX_SECONDS:
            # 短錄音：再跑一次拆得比較細的，音高差得夠遠才採用（見 pitch_split）
            try:
                loose, loose_voices = self._run(wav, workdir, track, seconds, ["--fb", LOOSE_FB])
                out["turns"], out["split"] = pitch_split(turns, loose, pitch_of(wav))
                rename = out["split"].pop("rename", None)
                if rename:  # 採用拆細的結果：子群的特徵照新的編號合併
                    out["voices"] = meeting_voices.regroup(loose_voices, rename)
            except Exception as exc:  # 第二次做不成就用第一次的結果
                out["split"] = {"error": f"{type(exc).__name__}"[:80]}
                out["turns"], out["voices"] = turns, voices
        try:
            add_pitch(out["voices"], out["turns"], wav)
        except Exception:
            pass
        out["tool_seconds"] = round(time.monotonic() - started, 2)
        return out

    def voices_of(self, wav, seconds=None):
        """一段錄音各群的聲音特徵（建立自己的聲音特徵用，跑一次主要設定）。工具或模型不在就回空。"""
        if not self.tool or not models_present(self.models):
            return {}
        import tempfile
        with tempfile.TemporaryDirectory(prefix="ownvoice-voice-") as tmp:
            turns, voices = self._run(wav, tmp, "clip", seconds, tool_options(seconds))
        return add_pitch(voices, turns, wav)

    def run_once(self, wav, workdir, track, seconds, options):
        return self._run(wav, workdir, track, seconds, options)[0]

    def _run(self, wav, workdir, track, seconds, options):
        """跑一次工具，回傳 (turns, 各群特徵)。原始結果含聲紋向量，讀完就刪。"""
        workdir = Path(workdir)
        workdir.mkdir(parents=True, exist_ok=True)
        raw = workdir / f"{track}.raw.json"
        try:
            raw.unlink()
        except OSError:
            pass
        try:
            done = subprocess.run([str(self.tool), "process", str(wav), "--mode", "offline", "--output", str(raw), *options],
                                  stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, timeout=tool_timeout(seconds))
        except subprocess.TimeoutExpired:
            raise DiarizeError("timeout", f"{int(tool_timeout(seconds))} 秒")
        except OSError as exc:
            raise DiarizeError("failed", f"{type(exc).__name__}: {exc}")
        try:
            if done.returncode != 0:
                err = (done.stderr or b"").decode("utf-8", "replace")
                if NO_SPEECH_MARK in err:  # 只有音樂、靜音：工具以結束碼 1 回報，這不是失敗
                    raise DiarizeError("no_speech", "工具回報沒有說話內容")
                tail = err.strip().splitlines()[-3:]
                raise DiarizeError("failed", f"結束碼 {done.returncode} " + " | ".join(tail)[:300])
            try:
                data = json.loads(raw.read_text(encoding="utf-8"))
            except (OSError, ValueError) as exc:
                raise DiarizeError("bad_output", f"{type(exc).__name__}")
            turns = parse_tool_output(data)
            try:
                voices = meeting_voices.clusters_from_raw(data)
            except Exception:
                voices = {}
            return turns, voices
        finally:
            try:  # 原始結果含聲紋向量，用完就刪
                raw.unlink()
            except OSError:
                pass


# ---------------------------------------------------------------- 快取

def _wav_key(wav):
    st = Path(wav).stat()
    return {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "tool_version": TOOL_VERSION, "settings": SETTINGS_VERSION}


MASK_KEY = "masked"
MASKED_TMP = ".{track}.masked.{pid}.wav"


def same_audio_key(cached, wav):
    """上次分人的鑰匙跟現在這個錄音檔對得上嗎（不看遮罩那一項：錄音沒變，遮罩照同一套算法就不會變）。讀不到檔丟 OSError。"""
    if not isinstance(cached, dict):
        return False
    return {k: v for k, v in cached.items() if k != MASK_KEY} == _wav_key(wav)


def _write_masked(source, path):
    """把遮掉提示音的那一條（meeting_system_audio.MaskedSource）寫成 16 kHz 單聲道 16-bit 暫存檔，給分人工具聽。"""
    import wave
    import numpy as np
    sr = 16000
    with wave.open(str(path), "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(sr)
        step = sr * 60
        for a in range(0, source.frames, step):
            x = source.read(a / sr, min(source.frames, a + step) / sr)
            w.writeframes(np.clip(np.round(x * 32768.0), -32768, 32767).astype("<i2").tobytes())


MASKED_NAME = re.compile(r"^\.(?P<track>[A-Za-z][A-Za-z_-]*)\.masked\.(?P<pid>\d{1,10})\.wav$")


def sweep_masked_temps(folder):
    """清掉這一場分人時留下的遮罩暫存檔（diarization/.<軌道>.masked.<行程>.wav，整條電腦聲音的複本，0.9.18）。
    拿到這一場的鎖之後呼叫（meeting_process.acquire_folder_lock；分人開始前 diarize_track 也呼叫）。
    只有拿著這一場的鎖的整理行程會寫這種檔，現在鎖在我們手上，所以留下來的都是被砍掉的行程的：不看檔名裡的行程編號
    還活不活著（被砍掉的行程編號可能已經被別的程式用掉，看編號會一直留著）。只刪：名字整個符合、diarization 不是捷徑
    而且真的在這一場的資料夾裡、檔案本身不是捷徑、是一般檔案。回傳刪了幾個。"""
    folder = Path(folder)
    workdir = folder / "diarization"
    n = 0
    try:
        if workdir.is_symlink() or not workdir.is_dir() or workdir.resolve(strict=True).parent != folder.resolve(strict=True):
            return 0
        entries = list(workdir.iterdir())
    except OSError:
        return 0
    for p in entries:
        m = MASKED_NAME.fullmatch(p.name)
        if not m:
            continue
        try:
            if p.is_symlink() or not p.is_file() or p.resolve(strict=True).parent != workdir.resolve(strict=True):
                continue
            p.unlink()
            n += 1
        except OSError:
            continue
    return n


def diarize_track(runner, folder, track, wav, seconds, progress=print, mask=None):
    """跑一條軌道的分人（錄音沒變就讀上次結果）。成功回傳 {"turns",...}，失敗丟 DiarizeError。
    mask（0.9.18）：這一條要遮掉的提示音 [(開始樣本, 結束樣本, 雜湊)]。有的話分人工具聽的是遮掉之後的暫存檔
    （放在 diarization/，分完就刪），鑰匙多一項 masked（遮罩的指紋）；沒有的話跟以前完全一樣。"""
    workdir = Path(folder) / "diarization"
    cache = workdir / f"{track}.json"
    voices_file = workdir / f"{track}.voices.json"
    if wav is None:
        # 這條的錄音已經清掉（0.9.17）：沒有錄音可以重分，沿用上次分人的結果；沒有就當成這條沒有人在講
        try:
            old = json.loads(cache.read_text(encoding="utf-8"))
            if isinstance(old, dict) and isinstance(old.get("turns"), list):
                return {**old, "cached": True, "audio_removed": True,
                        "voices": meeting_voices.read_session_voices(voices_file, old.get("key"))}
        except (OSError, ValueError, AttributeError):
            pass
        raise DiarizeError("no_speech", "這條的錄音已經清掉，也沒有上次分人的結果")
    key = _wav_key(wav)
    if mask:
        import meeting_system_audio
        key[MASK_KEY] = meeting_system_audio.mask_signature(mask)
    try:
        old = json.loads(cache.read_text(encoding="utf-8"))
        if old.get("key") == key and isinstance(old.get("turns"), list):
            return {**old, "cached": True, "voices": meeting_voices.read_session_voices(voices_file, key)}
    except (OSError, ValueError, AttributeError):
        pass
    progress(f"[分人] {track} 開始")
    if mask:
        import meeting
        import meeting_system_audio
        workdir.mkdir(parents=True, exist_ok=True)
        sweep_masked_temps(folder)
        tmp_wav = workdir / MASKED_TMP.format(track=track, pid=os.getpid())
        try:
            _write_masked(meeting_system_audio.MaskedSource(meeting.WavSource(wav), mask), tmp_wav)
            result = runner(tmp_wav, workdir, track, seconds)
        finally:
            try:
                tmp_wav.unlink()
            except OSError:
                pass
    else:
        result = runner(wav, workdir, track, seconds)
    out = {"key": key, "turns": result["turns"], "tool_seconds": result.get("tool_seconds")}
    if result.get("split") is not None:
        out["split"] = result["split"]
    workdir.mkdir(parents=True, exist_ok=True)
    voices = result.get("voices") or {}
    try:
        if voices:
            meeting_voices.write_session_voices(voices_file, key, voices)
        else:
            voices_file.unlink()
    except OSError:
        pass
    tmp = cache.with_name(f"{cache.name}.{os.getpid()}.tmp")
    tmp.write_text(json.dumps(out, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, cache)
    progress(f"[分人] {track} 完成：{len({t['speaker'] for t in out['turns']})} 人、{len(out['turns'])} 段、{out['tool_seconds']} 秒")
    return {**out, "cached": False, "voices": voices}


# ---------------------------------------------------------------- 掛到句子

def assign_turns(sentences, turns):
    """每一句掛重疊最多的說話人；沒有重疊就掛最近的一段。回傳 [(speaker, how, share)]。
    how 是 "overlap"／"nearest"／None（完全沒有分人結果）；share 是重疊時間佔這一句的比例。"""
    turns = sorted(turns, key=lambda t: t["start"])
    out = []
    for s in sentences:
        a, b = float(s["start"]), float(s["end"])
        if b <= a:
            b = a + 0.01
        overlap = {}
        for t in turns:
            if t["start"] >= b:
                break
            o = min(b, t["end"]) - max(a, t["start"])
            if o > 0:
                overlap[t["speaker"]] = overlap.get(t["speaker"], 0.0) + o
        if overlap:
            who = max(sorted(overlap), key=lambda k: overlap[k])
            out.append((who, "overlap", round(min(1.0, overlap[who] / (b - a)), 3)))
        elif turns:
            mid = (a + b) / 2
            best = min(turns, key=lambda t: 0.0 if t["start"] <= mid <= t["end"] else min(abs(t["start"] - mid), abs(t["end"] - mid)))
            out.append((best["speaker"], "nearest", 0.0))
        else:
            out.append((None, None, 0.0))
    return out


def speech_seconds(segments, source):
    segs = [s for s in segments if s.get("source") == source and not s.get("failed")]
    return sum(max(0.0, s["end"] - s["start"]) for s in segs), len(segs)


def track_plan(segments, track_names):
    """依軌道規則決定每條怎麼處理：{"mic": "me"|"diarize"|"fixed", "system": ...}，以及這場是不是線上會議。"""
    sys_seconds, sys_count = speech_seconds(segments, "system")
    online = "system" in track_names and sys_seconds >= SPEECH_MIN_SECONDS and sys_count >= SPEECH_MIN_SEGMENTS
    plan = {}
    for name in track_names:
        if online:
            plan[name] = "me" if name == "mic" else "diarize"
        elif name == "system":
            # 沒有電腦聲音：那條就算有零星片段（通知音被聽成字）也不分人，整條算一個「電腦聲音」
            plan[name] = "fixed"
        else:
            plan[name] = "diarize"
    return plan, online


def refine_sentences(rows, wav, offset, raw_ids):
    """rows：這條聲音、已經掛好說話人的句子（依時間）。量每一句的音高、交給 meeting_turns.refine 重判。
    改到的句子 speaker 換掉、speaker_was 記原本是誰、raw_ids 記怎麼改的。回傳只有數字的摘要（沒改就是空的）。"""
    import meeting_turns
    rows = sorted(rows, key=lambda s: (s["start"], s["end"]))
    if len({s.get("speaker") for s in rows if s.get("speaker")}) < 2:
        return {}
    pitches = meeting_turns.sentence_pitch_detail(wav, [(s["start"] - offset, s["end"] - offset) for s in rows])
    items = [{"start": s["start"], "end": s["end"], "speaker": s.get("speaker"), "text": s.get("text", ""), "hz": hz, "frames": n, "steady": st}
             for s, (hz, n, st) in zip(rows, pitches)]
    moves = meeting_turns.refine(items)
    counts = {}
    for i, target, how in moves:
        s = rows[i]
        s["speaker_was"], s["speaker"] = s["speaker"], target
        raw_ids[id(s)] = (how, raw_ids.get(id(s), (None, 0.0))[1])
        counts[how] = counts.get(how, 0) + 1
    if not moves:
        return {}
    return {"moved": len(moves), **counts, "sentences": len(rows), "pitched": sum(1 for hz, _, _ in pitches if hz)}


def label_speakers(folder, segments, tracks, offsets, runner, progress=print, voices=None, masks=None):
    """主入口：把 speaker（例如 "me"、"system:S2"）寫進 segments 每一句，回傳資訊 dict（存成 speakers.json）。
    tracks：{軌道名: (wav 路徑, 秒數)}；offsets：{軌道名: 該軌第 0 秒在整場的秒數}。任何錯誤都不往外丟。
    voices：meeting_voices.Voices（認人與「我的名字」）；None 就不認人、輸出跟以前一樣。
    masks：{軌道名: 要遮掉的提示音}（0.9.18，見 diarize_track）；沒有就跟以前一樣。"""
    voices_by_track = {}
    names = sorted({s["source"] for s in segments} | set(tracks))
    plan, online = track_plan(segments, names)
    info = {"version": DATA_VERSION, "status": "ok", "reason": None, "mode": "online" if online else "single_mic",
            "tool": runner.describe() if hasattr(runner, "describe") else {"name": TOOL_NAME, "version": TOOL_VERSION},
            "tracks": {}, "speakers": [], "me": ME if online else None,
            "names": {"timeline": None, "assignment": None},
            "echo": {"checked": False, "duplicates": []},
            "sentences": []}

    def run(plan):
        turns_by_track, failures, entries = {}, [], {}
        for name in names:
            how = plan.get(name)
            entry = {"rule": how}
            if how == "diarize":
                spoken, count = speech_seconds(segments, name)
                if name not in tracks or count == 0:
                    entry["status"] = "no_speech"
                else:
                    wav, seconds = tracks[name]
                    try:
                        res = diarize_track(runner, folder, name, wav, seconds, progress=progress,
                                            **({"mask": masks[name]} if masks and masks.get(name) else {}))
                        turns = [{**t, "start": round(t["start"] + offsets.get(name, 0.0), 3), "end": round(t["end"] + offsets.get(name, 0.0), 3)} for t in res["turns"]]
                        if not turns:
                            raise DiarizeError("no_speech")
                        turns_by_track[name] = turns
                        voices_by_track[name] = res.get("voices") or {}
                        entry.update(status="ok", turns=len(turns), raw_speakers=len({t["speaker"] for t in turns}),
                                     tool_seconds=res.get("tool_seconds"), cached=res.get("cached", False), settings=SETTINGS_VERSION)
                        if res.get("audio_removed"):
                            entry["audio_removed"] = True
                        if res.get("split") is not None:
                            entry["pitch_split"] = res["split"]
                    except DiarizeError as exc:
                        entry.update(status=exc.code, detail=exc.detail[:300])
                        if exc.code != "no_speech":   # 這一軌沒有說話內容不算失敗
                            failures.append(exc.code)
                    except Exception as exc:  # 分人絕不讓整理失敗
                        entry.update(status="failed", detail=f"{type(exc).__name__}: {exc}"[:300])
                        failures.append("failed")
            entries[name] = entry
        return turns_by_track, failures, entries

    turns_by_track, failures, entries = run(plan)
    if online and entries.get("system", {}).get("status") == "no_speech" and not failures:
        # 電腦聲音那條辨識出了字，分人工具卻說沒有人在講（只有音樂、提示音）：當成沒有電腦聲音，改分麥克風
        plan = {n: ("fixed" if n == "system" else "diarize") for n in names}
        online = False
        info.update(mode="single_mic", me=None, fallback="system_no_speech")
        turns_by_track, failures, entries = run(plan)
        entries["system"] = {"rule": "fixed", "status": "no_speech", "detail": "分人工具在電腦聲音裡找不到說話，退回只分麥克風"}
    info["tracks"] = entries

    needed = [n for n in names if plan.get(n) == "diarize" and entries[n].get("status") != "no_speech"]
    if not needed or failures:
        code = failures[0] if failures else "no_speech"
        info.update(status="skipped" if code == "no_speech" else "failed", reason=reason_text(code))
        for s in segments:
            s.pop("speaker", None)
        return info

    # 認人：靠聲音認出自己（只有面對面）與記住過的人；同一條聲音裡認成同一個人的幾群合併
    identity = {}
    maybe = {}   # 聲音像好幾位記住的人、分不出是誰的群 → 只給建議
    my_name = None
    if voices is not None:
        try:
            my_name = voices.display_me() if hasattr(voices, "display_me") else getattr(voices, "my_name", None)
        except Exception:
            my_name = getattr(voices, "my_name", None)
    if voices is not None:
        for name in sorted(turns_by_track):
            vs = voices_by_track.get(name) or {}
            if not vs:
                continue
            include_self = (not online) and name == "mic"
            amb = {}
            try:
                try:
                    found = voices.identify(vs, include_self, ambiguous=amb)
                except TypeError:
                    found = voices.identify(vs, include_self)
            except Exception:
                found = {}
            for raw, names in amb.items():
                if raw not in found:
                    maybe[f"{name}:{raw}"] = list(names)
            by_key = {}
            for raw, m in found.items():
                by_key.setdefault(m["key"], []).append(raw)
            rename, notes = {}, []
            for key, raws in sorted(by_key.items()):
                raws.sort(key=lambda r: (-float(vs[r].get("seconds") or 0.0), r))
                # 同一人被拆成兩群才合併：次要那群要跟主要那群彼此像、音高也接近；不然留著當另一位不知道是誰的人
                main = vs[raws[0]]
                apart = [r for r in raws[1:]
                         if meeting_voices.cosine(vs[r].get("vector"), main.get("vector")) < meeting_voices.MERGE_MUTUAL
                         or meeting_voices.semitones(vs[r].get("pitch_hz"), main.get("pitch_hz")) > meeting_voices.MERGE_PITCH_SEMITONES]
                raws = [r for r in raws if r not in apart]
                m = found[raws[0]]
                target = ME if m["is_me"] else raws[0]
                for r in raws:
                    rename[r] = target
                final = ME if target == ME else f"{name}:{target}"
                identity[final] = {"how": "self" if key == "self" else "remembered", "name": m.get("name"), "is_me": m["is_me"],
                                   "clusters": raws, "track": name, "person": key.partition(":")[2] if key.startswith("person:") else None}
                notes.append({"how": identity[final]["how"], "clusters": len(raws), "score": max(found[r]["score"] for r in raws),
                              "second": found[raws[0]]["second"], **({"kept_apart": len(apart)} if apart else {})})
            if rename:
                turns_by_track[name] = [{**t, "speaker": rename.get(t["speaker"], t["speaker"])} for t in turns_by_track[name]]
            entries[name]["voice_matches"] = notes
        if ME in identity:
            info.update(me=ME, me_by="voice")

    # 掛到每一句
    raw_ids = {}
    for name in names:
        rows = [s for s in segments if s.get("source") == name and not s.get("failed")]
        rule = plan.get(name)
        if rule == "me":
            for s in rows:
                s["speaker"] = ME
                raw_ids[id(s)] = ("rule", 1.0)
        elif rule == "fixed":
            for s in rows:
                s["speaker"] = f"{name}:all"
                raw_ids[id(s)] = ("rule", 1.0)
        elif name in turns_by_track:
            for s, (who, how, share) in zip(rows, assign_turns(rows, turns_by_track[name])):
                s["speaker"] = (ME if who == ME else f"{name}:{who}") if who else None
                raw_ids[id(s)] = (how, share)
            # 逐句重判：快速一問一答被併給同一個人時，用每一句的音高改回去（證據不夠就不改）
            try:   # 錄音清掉的那條（wav 是 None）量不了音高：照分人工具的結果，不逐句重判
                moved = refine_sentences(rows, tracks[name][0], offsets.get(name, 0.0), raw_ids) if tracks.get(name, (None,))[0] is not None else {}
            except Exception as exc:
                moved = {"error": type(exc).__name__}
            if moved:
                entries[name]["refined"] = moved

    # 編號：「我」固定；其他照第一次開口的時間排成 說話人 1、2…（只算真的掛到句子的）
    order, seconds = [], {}
    for s in sorted(segments, key=lambda s: (s["start"], s["end"])):
        who = s.get("speaker")
        if not who or s.get("failed"):
            continue
        seconds[who] = seconds.get(who, 0.0) + max(0.0, s["end"] - s["start"])
        if who not in order:
            order.append(who)
    labels, n = {}, 0
    for who in order:
        if who == ME:
            labels[who] = ME_LABEL
        elif who.endswith(":all"):
            labels[who] = "電腦聲音"
        else:
            n += 1
            labels[who] = f"{SPEAKER_WORD} {n}"
    total = sum(seconds.values()) or 1.0
    for who in order:
        track, _, raw = who.partition(":")
        entry = {"id": who, "label": labels[who], "track": track if who != ME else "mic", "tool_id": raw if who != ME else None,
                 "seconds": round(seconds[who], 1), "share": round(seconds[who] / total, 3),
                 "is_me": who == ME, "name": None, "name_source": None}
        found = identity.get(who)
        if found:
            entry["clusters"] = found["clusters"]
            entry["voice"] = found["how"]
            if found["how"] == "remembered" and not found["is_me"]:
                entry.update(name=found["name"], name_source="remembered", person=found["person"])
        elif raw and raw != "all" and who != ME:
            entry["clusters"] = [raw]
            if who in maybe:
                entry["maybe"] = maybe[who]
        if who == ME and my_name:
            entry.update(name=my_name, name_source="my_name")
        info["speakers"].append(entry)
    for s in segments:
        if s.get("failed") or not s.get("speaker"):
            continue
        how, share = raw_ids.get(id(s), (None, 0.0))
        row = {"start": s["start"], "end": s["end"], "track": s["source"], "speaker": s["speaker"],
               "label": labels.get(s["speaker"]), "matched": how, "overlap_share": share, "echo_of": None}
        if s.get("speaker_was"):
            row["was"] = s.pop("speaker_was")
        info["sentences"].append(row)
    info["labels"] = labels
    return info


def label_of(info, speaker):
    if not info or info.get("status") != "ok" or not speaker:
        return None
    return (info.get("labels") or {}).get(speaker)


NAME_SOURCES = ("my_name", "remembered", "user")   # 會出現在記錄上的名字只有這三種：我的名字、聲音認出記住的人、使用者確認或改的
# 從對話推測、聲音分不出是哪一位的，都只是建議（notes.json 的 suggestions），不放進記錄。


def plain_label(label):
    """存在檔案裡的稱呼 → 記錄上顯示的：舊場次的「說話人 N」顯示成「說話者 N」。"""
    return OLD_LABEL.sub(lambda m: SPEAKER_WORD + m.group(1), label) if isinstance(label, str) else label


def display_name(sp):
    """記錄上顯示的稱呼：有確定的名字用名字，沒有就是「說話者 N」／「我」。舊檔裡推測來的名字（name_source="inferred"）不顯示。"""
    name = (sp.get("name") or "").strip()
    if not name or sp.get("name_source") not in NAME_SOURCES:
        return plain_label(sp["label"])
    return name


def display_labels(info):
    """{說話人編號: 記錄上顯示的稱呼}；沒分人就空。"""
    if not info or info.get("status") != "ok":
        return {}
    return {sp["id"]: display_name(sp) for sp in info.get("speakers") or []}


def summary_line(info):
    """會議記錄開頭那一行：誰講了多少；沒分人就是原因。名字是推測的，在比例旁邊說一聲。"""
    if not info:
        return None
    if info.get("status") != "ok":
        return info.get("reason") or reason_text("failed")
    parts = []
    for sp in sorted(info["speakers"], key=lambda x: -x["seconds"]):
        parts.append(f"{display_name(sp)}（{round(sp['share'] * 100)}%）")
    return "說話者（依講話時間）：" + "、".join(parts)


# ---------------------------------------------------------------- 會議中記下的「誰在講話」（給之後對名字用）

APP_LAG_S = 0.75  # 會議 App 亮起講者的標示，大約比聲音晚這麼多


def load_speaker_timeline(path, base_ns=None, end_s=None):
    """讀 speaker-timeline.jsonl（App 在錄音中寫的）。回傳
    {"intervals": [{"start","end","name","app"}], "participants": {app: [名字]}, "me": {app: 名字}, "apps": [...], "rows": n, "bad_rows": n}。
    時間換成整場的秒數：有 base_ns（錄音第 0 個樣本的系統時鐘）就用 host_ns 換，否則用列上的 t。
    名字只在這個函式的回傳值裡，不寫進任何紀錄。"""
    out = {"intervals": [], "participants": {}, "me": {}, "apps": [], "rows": 0, "bad_rows": 0}
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()
    except OSError:
        return out
    open_since = {}  # (app, name) -> 開始秒數
    last_t = 0.0
    for line in lines:
        if not line.strip():
            continue
        try:
            row = json.loads(line)
            if base_ns is not None and row.get("host_ns") is not None:
                t = (int(row["host_ns"]) - int(base_ns)) / 1e9
            else:
                t = float(row["t"])
            app = str(row.get("app") or "")
        except (ValueError, TypeError, KeyError):
            out["bad_rows"] += 1
            continue
        out["rows"] += 1
        last_t = max(last_t, t)
        if app and app not in out["apps"]:
            out["apps"].append(app)
        if isinstance(row.get("participants"), list):
            out["participants"][app] = [str(x) for x in row["participants"] if isinstance(x, str)]
        if isinstance(row.get("me"), str):
            out["me"][app] = row["me"]
        if isinstance(row.get("speaking"), list):
            now = {(app, str(x)) for x in row["speaking"] if isinstance(x, str) and x.strip()}
            for key in list(open_since):
                if key[0] == app and key not in now:
                    start = open_since.pop(key)
                    out["intervals"].append({"start": round(max(0.0, start - APP_LAG_S), 3), "end": round(max(0.0, t - APP_LAG_S), 3), "name": key[1], "app": app})
            for key in now:
                open_since.setdefault(key, t)
        if row.get("event") == "stopped":
            for key in [k for k in open_since if k[0] == app or not app]:
                start = open_since.pop(key)
                out["intervals"].append({"start": round(max(0.0, start - APP_LAG_S), 3), "end": round(max(0.0, t - APP_LAG_S), 3), "name": key[1], "app": key[0]})
    stop = end_s if end_s is not None else last_t
    for key, start in open_since.items():
        out["intervals"].append({"start": round(max(0.0, start - APP_LAG_S), 3), "end": round(max(0.0, stop - APP_LAG_S), 3), "name": key[1], "app": key[0]})
    out["intervals"] = [iv for iv in sorted(out["intervals"], key=lambda iv: (iv["start"], iv["name"])) if iv["end"] > iv["start"]]
    return out
