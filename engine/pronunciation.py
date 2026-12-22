"""Private, human-reviewed pronunciation preferences and audition helpers.

Written text is never rewritten in place. A new installation has no rules.
"""
import difflib
import json
import os
from pathlib import Path
import re
import stat


class PronunciationPreferences:
    MAX_BYTES = 64 * 1024
    MAX_RULES = 32

    def __init__(self, data_dir):
        self.path = Path(data_dir) / "pronunciation.json"

    def _read(self):
        # No network/notes-folder lookup or built-in personal defaults. Re-read so
        # deleting a preference takes effect without restarting the worker.
        try:
            fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return []
        except OSError:
            raise ValueError("發音偏好檔無法安全讀取；請檢查 pronunciation.json，或關閉個人發音偏好") from None
        try:
            with os.fdopen(fd, "rb") as handle:
                info = os.fstat(handle.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size > self.MAX_BYTES:
                    raise ValueError("檔案大小或格式不支援")
                raw = handle.read(self.MAX_BYTES + 1)
            if len(raw) > self.MAX_BYTES:
                raise ValueError("檔案過大")
            def unique_object(pairs):
                result = {}
                for key, value in pairs:
                    if key in result:
                        raise ValueError("重複欄位")
                    result[key] = value
                return result
            data = json.loads(raw, object_pairs_hook=unique_object)
            if not isinstance(data, dict) or type(data.get("schema_version")) is not int or data["schema_version"] != 1:
                raise ValueError("需要 schema_version 1")
            rules = data.get("rules")
            if not isinstance(rules, list) or len(rules) > self.MAX_RULES:
                raise ValueError("規則數超出範圍")
            seen, validated = set(), []
            for row in rules:
                if not isinstance(row, dict) or row.get("human_verified") is not True or row.get("approved_for_use") is not True:
                    raise ValueError("規則需要本人確認並允許使用")
                word, spoken = row.get("word"), row.get("spoken_word")
                if not all(isinstance(value, str) and re.fullmatch(r"[\u4e00-\u9fff]{2}", value) for value in (word, spoken)):
                    raise ValueError("對應詞必須各為兩個中文字")
                if word == spoken or word in seen:
                    raise ValueError("規則重複或沒有變更")
                zhuyin = row.get("expected_zhuyin")
                if not isinstance(zhuyin, str) or not re.fullmatch(r"[ㄅ-ㄩ]{1,4}[ˊˇˋ˙]? [ㄅ-ㄩ]{1,4}[ˊˇˋ˙]?", zhuyin):
                    raise ValueError("需要兩個音節的注音目標")
                scope = row.get("verified_scope")
                if not isinstance(scope, str) or not scope.strip() or len(scope) > 160:
                    raise ValueError("需要有界的本人驗收範圍")
                seen.add(word)
                validated.append({"word": word, "spoken_word": spoken, "expected_zhuyin": zhuyin,
                                  "verified_scope": scope})
            return validated
        except (ValueError, TypeError, UnicodeError, OSError, RecursionError):
            raise ValueError("發音偏好檔無效；請修正 pronunciation.json，或關閉個人發音偏好後再產生旁白") from None

    def status(self):
        try:
            rules = self._read()
            return {"available": bool(rules), "rules": [{"word": row["word"], "expected_zhuyin": row["expected_zhuyin"]} for row in rules]}
        except ValueError as error:
            return {"available": False, "rules": [], "warning": str(error)}

    def apply(self, text, enabled=True):
        if type(enabled) is not bool:
            raise ValueError("use_pronunciation_preferences 必須是 true 或 false")
        rules = self._read() if enabled else []
        counts = {}
        by_word = {row["word"]: row for row in rules}
        def replace(match):
            word = match.group(0)
            counts[word] = counts.get(word, 0) + 1
            return by_word[word]["spoken_word"]
        # A single pass over original matches prevents A→B→C cascades.
        spoken_text = re.sub("|".join(map(re.escape, by_word)), replace, text) if rules else text
        applied = [{"word": row["word"], "expected_zhuyin": row["expected_zhuyin"],
                    "count": counts[row["word"]], "verified_scope": row["verified_scope"]}
                   for row in rules if row["word"] in counts]
        return {"original_text": text, "spoken_text": spoken_text, "applied_rules": applied}


def pronunciation_candidate(text, word, spoken_word, expected_zhuyin):
    """Create a separate, auditable model-input copy for one two-syllable test.

    Homophone spelling is a hypothesis, not a phoneme API or an approved rule.
    Callers must keep original_text for history/subtitles and obtain listening
    evidence before using any candidate beyond an explicit experiment.
    """
    if not isinstance(text, str) or not text.strip() or len(text) > 300:
        raise ValueError("Candidate text must contain 1–300 characters")
    if not all(isinstance(value, str) and re.fullmatch(r"[\u4e00-\u9fff]{2}", value) for value in (word, spoken_word)):
        raise ValueError("This experiment requires two Chinese characters per word")
    if word == spoken_word or text.count(word) != 1:
        raise ValueError("Select exactly one occurrence and a different spoken spelling")
    if not isinstance(expected_zhuyin, str) or not expected_zhuyin.strip():
        raise ValueError("Expected pronunciation must be recorded")
    start = text.index(word)
    return {"original_text": text, "spoken_text": text[:start] + spoken_word + text[start+len(word):],
            "word": word, "spoken_word": spoken_word, "expected_zhuyin": expected_zhuyin,
            "range": [start, start+len(word)], "method": "experimental_homophone_spelling",
            "human_verified": False, "production_enabled": False}


def locate_target(words, sentence, target):
    """Approximate ASR alignment, never a pronunciation verdict.

    Word timestamps containing multiple characters are divided uniformly, so
    syllable boundaries are estimates. Context alignment also exposes targets
    the ASR rendered with different characters; no hidden spelling correction.
    """
    from text_rules import traditional
    chars, intervals = [], []
    compact = lambda s: re.sub(r"[\W_]+", "", traditional(s))
    for item in words:
        word = compact(item.get('word', ''))
        start, end = float(item['start']), float(item['end'])
        for index, char in enumerate(word):
            chars.append(char)
            intervals.append((start+(end-start)*index/len(word), start+(end-start)*(index+1)/len(word)))
    recognized, expected = ''.join(chars), compact(sentence)
    target = compact(target)
    position = expected.index(target)
    matcher = difflib.SequenceMatcher(None, expected, recognized, autojunk=False)
    aligned = {}
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        if tag == 'equal':
            aligned.update({i1+n: j1+n for n in range(i2-i1)})
    if all(position+n in aligned for n in range(len(target))):
        indices = [aligned[position+n] for n in range(len(target))]
        method = 'asr_character_timestamp_estimate'
    else:
        left = aligned.get(position-1)
        right = aligned.get(position+len(target))
        if left is None or right is None or not 1 <= right-left-1 <= 4:
            return {"available": False, "reason": "No unambiguous short context alignment"}
        indices = list(range(left+1, right))
        method = 'neighbor_context_timestamp_estimate'
    start, end = intervals[indices[0]][0], intervals[indices[-1]][1]
    if end <= start or end-start > 2:
        return {"available": False, "reason": "Unreliable timestamp interval"}
    return {"available": True, "start": start, "end": end, "asr_fragment": ''.join(chars[i] for i in indices),
            "method": method, "syllable_boundary_verified": False, "tone_verified": False}


def pitch_track(audio, sample_rate):
    """Autocorrelation F0 evidence only. Not a tone/syllable classifier.

    Retains raw observations instead of smoothing away creak, octave jumps or
    weak voicing. Confidence and alignment must be considered when listening.
    """
    import numpy as np
    from scipy.signal import find_peaks, resample_poly
    import math
    audio = np.asarray(audio, dtype=np.float64).reshape(-1)
    target_rate = 8000
    divisor = math.gcd(sample_rate, target_rate)
    audio = resample_poly(audio, target_rate//divisor, sample_rate//divisor)
    size, hop = 400, 40  # 50 ms window, 5 ms hop
    low, high = int(target_rate/400), int(target_rate/60)
    result = []
    for start in range(0, max(0, len(audio)-size+1), hop):
        frame = audio[start:start+size]
        rms = float(np.sqrt(np.mean(frame*frame)))
        if rms < .003:
            continue
        frame = (frame-frame.mean()) * np.hanning(size)
        acf = np.correlate(frame, frame, 'full')[size-1:]
        # Compensate overlap length, but cap the longest-period advantage.
        acf = acf / np.maximum(np.arange(size, 0, -1)/size, .5)
        if acf[0] <= 1e-12:
            continue
        acf /= acf[0]
        peaks, _ = find_peaks(acf[low:high+1])
        peaks = peaks + low
        if not len(peaks):
            continue
        best = float(max(acf[peaks]))
        # First strong periodic peak reduces integer-multiple octave errors.
        candidates = peaks[acf[peaks] >= max(.65, best*.94)]
        if not len(candidates):
            continue
        lag = int(candidates[0])
        result.append({"time": round((start+size/2)/target_rate, 4), "f0_hz": round(target_rate/lag, 2),
                       "periodicity": round(float(acf[lag]), 3), "rms": round(rms, 5)})
    return result


def pitch_summary(track, start, end):
    import numpy as np
    usable = [row for row in track if start <= row['time'] <= end]
    if len(usable) < 8 or end-start < .08:
        return {"available": False, "reason": "Insufficient voiced frames", "frames": len(usable)}
    values = np.array([row['f0_hz'] for row in usable])
    quarter = max(2, len(values)//4)
    first, last = float(np.median(values[:quarter])), float(np.median(values[-quarter:]))
    return {"available": True, "frames": len(usable), "first_quarter_hz": round(first, 2),
            "last_quarter_hz": round(last, 2), "end_minus_start_semitones": round(float(12*np.log2(last/first)), 2),
            "range_hz": [round(float(np.percentile(values, 10)), 2), round(float(np.percentile(values, 90)), 2)],
            "tone_verified": False}
