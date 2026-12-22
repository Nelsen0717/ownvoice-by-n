"""逐句重判：分人工具把快速一問一答併給同一個人時，用每一句的音高把明顯不是他的句子改回去。全本機。

為什麼要有這一步
- 分人工具看的是幾秒長的聲音片段。兩個人 0.5–2 秒一句地快速來回時，它常把整段都算給講比較多的那一位。
- 辨識出來的句子本身多半切在換人的地方，所以「每一句是誰講的」可以再判一次。

怎麼判（寧可不改、不要改錯）
1. 量每一句的音高（基頻中位數；只量有聲的 10 毫秒格，至少 MIN_FRAMES 格才算量得到）。只量音高，不辨識內容。
2. 每位說話人的音高位置＝他名下量得到的句子，依有聲格數加權取中位數（至少 PROFILE_MIN_FRAMES 格才算數）。
3. 一句只有同時符合下面幾件事才改：
   - 這一句不長（< MAX_MOVE_SECONDS）：長句分人工具本來就比較準，不動。
   - 跟原本那位的音高位置差至少 AWAY_SEMITONES 個半音（約一男一女的差距）。
   - 有別的說話人比原本那位近至少 CLOSER_SEMITONES 個半音；兩位的音高位置本身也要差至少 SEPARATED_SEMITONES。
     音高相近的兩個人（同性別、嗓音接近）永遠不會符合，所以這一步對他們什麼都不改。
   - 改給的那一位一定要在附近（NEAR_SECONDS 內）講過話：一問一答才有對方；自己拉高嗓門喊人、對方很久之後才出現，就不改。
   - 符合的候選人如果不只一位，而且彼此音高分不開，就看誰在附近講過話、而且明顯比另一位近；分不出來就不改。
   - 要有一問一答撐著（第四輪改的）：音高只是必要條件。男生激動、感嘆時音高會進到女生的範圍，光靠音高分不出來，
     所以只有「改了以後，問的人和答的人從同一位變成不同位」才改：上一句是 cur 緊接著問的、或這一句是問句而 cur 緊接著答。
     原本問與答已經是不同人（對方問、他激動短答），改了會變成自問自答，就不改。前後都是陳述或感嘆，只憑音高不改。
     緊接在一句因為問答改給同一位的句子之後、原本也是同一位、音高證據一樣強的下一句，可以跟著走（對方反問、自己接著答）。
     限制：聲音激動、或兩個人音高相近時，這一步不會改，只能手動 move。
   - 音高要量得穩（第三輪加的）：有聲的格子裡，有三成以上落在中位數的半倍或兩倍附近（八度跳），
     或不到四分之一落在中位數上下 3 個半音內（雜音、音樂、笑聲），這一句就當量不準，不動。
4. 量不到音高的極短句（≤ SHORT_SECONDS），只有在「前一句是同一位問的問句、下一句又是他」時，才改給附近正在跟他對話的那一位。
5. 整句只有語助詞或笑聲（「嗯」「呃」「哈哈哈」）不動：不像說話，音高與輪替都不可靠。
6. 只在已有的說話人之間改，不會因為音高多出新的說話人。結果只記數字與原本是誰（was），可以對照。
"""
import math
import re

MIN_FRAMES = 5
PROFILE_MIN_FRAMES = 20
MAX_MOVE_SECONDS = 3.0
AWAY_SEMITONES = 6.0
CLOSER_SEMITONES = 3.0
SEPARATED_SEMITONES = 6.0
SAME_PITCH_SEMITONES = 4.0
NEAR_SECONDS = 15.0
SHORT_SECONDS = 2.0
QUESTION_GAP_SECONDS = 1.5
FOLLOW_MARGIN_SEMITONES = 1.5   # 跟著走的那一句，音高要比其他在場的人近這麼多

OCTAVE_SHARE = 0.3
STEADY_SHARE = 0.25
FILLER = r"[\s，,。.！!？?…~～、]*(?:[嗯呃恩唔欸誒啊阿喔哦噢哈呵嘿嘻呼唉哎咦嗚嘖hmHMuUaAhH]+)[\s，,。.！!？?…~～、]*"

HOP_S = 0.01
WIN_S = 0.04
FLOOR_RMS = 10 ** (-45 / 20)
LO_HZ, HI_HZ = 70.0, 350.0
VOICED_RATIO = 0.45


def semitones(a, b):
    return abs(12 * math.log2(a / b)) if a and b else 0.0


def frame_pitches(x, sr):
    """一段聲音每 10 毫秒一格的基頻（只回有聲的格）。"""
    import numpy as np
    win, hop = int(sr * WIN_S), int(sr * HOP_S)
    if len(x) < win:
        return []
    starts = np.arange(0, len(x) - win, hop)
    if not len(starts):
        return []
    frames = np.stack([x[i:i + win] for i in starts]) * np.hanning(win)
    loud = np.sqrt((frames ** 2).mean(axis=1)) >= FLOOR_RMS
    frames = frames[loud]
    if not len(frames):
        return []
    spec = np.fft.rfft(frames, 2 * win)
    ac = np.fft.irfft(spec * np.conj(spec))[:, :win]
    lo, hi = int(sr / HI_HZ), int(sr / LO_HZ)
    hi = min(hi, win - 1)
    if hi <= lo:
        return []
    k = lo + np.argmax(ac[:, lo:hi], axis=1)
    ok = (ac[:, 0] > 0) & (ac[np.arange(len(frames)), k] > VOICED_RATIO * ac[:, 0])
    return list((sr / k[ok]).astype(float))


def steady(frames_hz, hz):
    """這一句的音高量得穩不穩：八度跳的格子不多、大部分格子在中位數附近。"""
    if not frames_hz or not hz:
        return False
    octave = sum(1 for f in frames_hz if min(semitones(f, hz / 2), semitones(f, hz * 2)) <= 1.5)
    near = sum(1 for f in frames_hz if semitones(f, hz) <= 3.0)
    return octave / len(frames_hz) < OCTAVE_SHARE and near / len(frames_hz) >= STEADY_SHARE


def sentence_pitch_detail(wav, spans):
    """跟 sentence_pitches 一樣，另外回傳每一句量得穩不穩：[(Hz 或 None, 有聲格數, 穩不穩)]。"""
    return [(hz, n, st) for hz, n, st in _measure(wav, spans)]


def sentence_pitches(wav, spans):
    """spans：[(開始秒, 結束秒)]（以這個錄音檔為準）。回傳 [(Hz 或 None, 有聲格數)]；讀不到就全部 (None, 0)。"""
    return [(hz, n) for hz, n, _ in _measure(wav, spans)]


def _measure(wav, spans):
    import numpy as np
    import soundfile as sf
    out = []
    try:
        with sf.SoundFile(str(wav)) as f:
            sr = f.samplerate
            for a, b in spans:
                if b <= a:
                    out.append((None, 0, False))
                    continue
                f.seek(max(0, int(a * sr)))
                x = f.read(max(0, int((b - a) * sr)), dtype="float32", always_2d=True).mean(axis=1)
                p = frame_pitches(x, sr)
                hz = float(np.median(p)) if len(p) >= MIN_FRAMES else None
                out.append((hz, len(p), steady(p, hz)))
    except Exception:
        return [(None, 0, False)] * len(spans)
    return out


def _weighted_median(pairs):
    pairs = sorted(pairs)
    total = sum(w for _, w in pairs)
    acc = 0.0
    for v, w in pairs:
        acc += w
        if acc >= total / 2:
            return v
    return None


def profiles(items):
    """{說話人: 音高位置 Hz}；量得到的格數不夠的人不列。"""
    by = {}
    for it in items:
        if it.get("hz") and it.get("frames", 0) >= MIN_FRAMES and it.get("speaker"):
            by.setdefault(it["speaker"], []).append((it["hz"], it["frames"]))
    return {who: _weighted_median(rows) for who, rows in by.items() if sum(w for _, w in rows) >= PROFILE_MIN_FRAMES}


def _nearest_gap(items, i, who):
    t = (items[i]["start"] + items[i]["end"]) / 2
    gaps = [min(abs(it["start"] - t), abs(it["end"] - t)) for j, it in enumerate(items) if j != i and it.get("speaker") == who]
    return min(gaps) if gaps else None


def _pick_by_time(items, i, candidates):
    """幾位音高分不開的候選人：選附近講過話、而且明顯比其他人近的那位；分不出來回 None。"""
    gaps = sorted(((_nearest_gap(items, i, w), w) for w in candidates), key=lambda g: (g[0] is None, g[0] or 0.0))
    first = gaps[0]
    if first[0] is None or first[0] > NEAR_SECONDS:
        return None
    if len(gaps) > 1 and gaps[1][0] is not None and gaps[1][0] < 2 * max(first[0], 1.0):
        return None
    return first[1]


def _is_filler(text):
    return bool(re.fullmatch(FILLER, text or "")) or not (text or "").strip()


def _qa_support(items, i, target, cur, chained, prof_away=lambda x: False, can_follow=True):
    """靠音高改這一句，要有一問一答撐著（第四輪）。回傳 "qa"、"follow" 或 None。
    - 上一句是問句（緊接著）：問的人就是 cur → 改了以後問答變成不同人，算支持；問的人是 target → 改了變成自問自答，不改。
    - 這一句本身是問句、下一句緊接著是 cur 答 → 改了以後問答變成不同人，算支持；下一句是 target → 不改；
      前一句也是 cur、音高一樣跑到對方那邊卻沒改（他自己激動起來連問），不改。
    - 上一句剛因為問答被改給 target、原本也是 cur、緊接著 → 跟著走（對方反問、自己接著答的連續兩句）；
      但這一句的音高要比附近（NEAR_SECONDS 內）講過話的其他人明顯更接近 target（can_follow），不然不跟（三個人時另一位接話）。
    - 前後都是陳述或感嘆：沒有支持，只憑音高不改。"""
    it = items[i]
    prev = items[i - 1] if i > 0 else None
    nxt = items[i + 1] if i + 1 < len(items) else None
    if can_follow and prev and i - 1 in chained and prev.get("speaker") == target and chained[i - 1] == cur \
            and it["start"] - prev["end"] <= QUESTION_GAP_SECONDS:
        return "follow"
    if prev and it["start"] - prev["end"] <= QUESTION_GAP_SECONDS and _is_question(prev.get("text")):
        asker = prev.get("speaker")
        if asker == target:
            return None
        if asker == cur:
            return "qa"
    if nxt and nxt["start"] - it["end"] <= QUESTION_GAP_SECONDS and _is_question(it.get("text")):
        if nxt.get("speaker") == target:
            return None
        # 前一句也是 cur、緊接著、音高一樣跑到對方那邊卻沒被改：是 cur 自己激動起來連問，不改
        excited = (prev is not None and prev.get("speaker") == cur and i - 1 not in chained and prev.get("hz")
                   and it["start"] - prev["end"] <= QUESTION_GAP_SECONDS and prof_away(prev))
        if nxt.get("speaker") == cur and not excited:
            return "qa"
    return None


# 不求回答的說法：說完通常是自己接著講，不能拿來當「一問一答」
RHETORICAL = re.compile(r"(?:你|妳|您)(?:知道|懂|曉得|相信)(?:嗎|嘛)|不是(?:嗎|嘛)|不是(?:很|蠻|滿|超|也|就)?[^，,。？?\s]{0,3}(?:嗎|嘛)|有沒有搞錯|怎麼可能")
# 轉述別人的問題：「他就問我說你要去嗎」「她問說…」
QUOTED_QUESTION = re.compile(r"(?:問|說)(?:我|他|她|你|我們|他們)?說|(?:他|她|他們|她們|人家|對方|老闆|客人)[^，,。？?]{0,4}(?:問|說)")


def _is_question(text):
    """便宜的問句判斷（不辨識意思）：問號、「嗎」、句尾「對不對／是不是」、很短的「…呢」。
    反問與轉述不算；「我還沒決定呢」這種較長、沒問號的「呢」不算。"""
    t = (text or "").strip()
    core = re.sub(r"[？?！!。.，,～~\s]+$", "", t)
    if not core or RHETORICAL.search(core[-10:]) or QUOTED_QUESTION.search(core):
        return False
    if t.endswith(("？", "?")):
        return True
    return core.endswith("嗎") or (core.endswith("呢") and len(core) <= 4) or "對不對" in core[-6:] or "是不是" in core[-6:]


def refine(items, keep=()):
    """items：同一條聲音、依時間排好的句子 [{"start","end","speaker","text","hz","frames"}]。
    keep：不動的說話人（例如使用者指定過的）。回傳 [(index, 新說話人, "pitch"|"turn_taking")]，並直接改 items 的 speaker。"""
    prof = profiles(items)
    moves = []
    if len(prof) < 2:
        return moves
    chained = {}   # 因為問答支持改掉的句子 → 原本是誰
    for i, it in enumerate(items):
        cur = it.get("speaker")
        if not cur or cur in keep or cur not in prof:
            continue
        hz, dur = it.get("hz"), it["end"] - it["start"]
        if not hz or it.get("frames", 0) < MIN_FRAMES or dur >= MAX_MOVE_SECONDS or it.get("steady") is False or _is_filler(it.get("text")):
            continue
        away = semitones(hz, prof[cur])
        if away < AWAY_SEMITONES:
            continue
        cands = [w for w, p in prof.items() if w != cur and w not in keep
                 and semitones(p, prof[cur]) >= SEPARATED_SEMITONES and semitones(hz, p) <= away - CLOSER_SEMITONES]
        if not cands:
            continue
        prev_target = items[i - 1].get("speaker") if i - 1 in chained and chained[i - 1] == cur else None
        others = [w for w in prof if w not in (cur, prev_target)
                  and (_nearest_gap(items, i, w) or 1e9) <= NEAR_SECONDS]   # 附近有講話的其他人
        can_follow = bool(prev_target in prof and all(
            semitones(hz, prof[prev_target]) <= semitones(hz, prof[w]) - FOLLOW_MARGIN_SEMITONES for w in others))
        if prev_target in cands and can_follow:
            target = prev_target   # 跟著上一句（因為問答剛改給這一位）
        elif len(cands) > 1:
            best = min(cands, key=lambda w: semitones(hz, prof[w]))
            close = [w for w in cands if semitones(prof[w], prof[best]) < SAME_PITCH_SEMITONES]
            target = best if len(close) == 1 else _pick_by_time(items, i, close)
        else:
            target = cands[0]
        why = None
        if target:
            gap = _nearest_gap(items, i, target)
            if gap is not None and gap <= NEAR_SECONDS:
                why = _qa_support(items, i, target, cur, chained,
                                  lambda x: semitones(x["hz"], prof[cur]) >= AWAY_SEMITONES, can_follow=can_follow)
            # 對方不在附近、或沒有問答撐著（激動、感嘆、被量成高八度）：只憑音高不改
        if target and why:
            if why == "qa":
                chained[i] = cur   # 只有靠問答改的句子，下一句才能跟著走
            it["speaker"] = target
            moves.append((i, target, "pitch"))
    # 量不到音高的極短句：夾在同一位的問句與他的下一句之間 → 是對方答的
    for i in range(1, len(items) - 1):
        it, prev, nxt = items[i], items[i - 1], items[i + 1]
        cur = it.get("speaker")
        if not cur or cur in keep or it.get("hz") or it["end"] - it["start"] > SHORT_SECONDS or _is_filler(it.get("text")):
            continue
        if prev.get("speaker") != cur or nxt.get("speaker") != cur or not _is_question(prev.get("text")):
            continue
        if it["start"] - prev["end"] > QUESTION_GAP_SECONDS or nxt["start"] - it["end"] > QUESTION_GAP_SECONDS:
            continue
        others = sorted({x.get("speaker") for x in items if x.get("speaker") and x.get("speaker") != cur and x.get("speaker") not in keep})
        target = _pick_by_time(items, i, others) if others else None
        if target:
            it["speaker"] = target
            moves.append((i, target, "turn_taking"))
    return moves
