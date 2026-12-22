#!/usr/bin/env python3
"""產生原聲的三個提示音：start.wav（開始錄音）、stop.wav（結束錄音）、done.wav（文字已貼入）。

只用標準函式庫（wave、math、struct），沒有亂數，每次重跑得到一模一樣的檔案。
輸出：assets/sounds/*.wav，48000 Hz、16-bit、單聲道，每個 120 到 200 毫秒。

設計取向是「安靜、細緻、不像警告音」，參考 Apple 的細微介面音：
- 音色是純正弦波加一點二次諧波。二次諧波衰減得比基音快，一開頭帶一點亮度，
  尾巴留下乾淨的正弦，像輕敲玻璃而不是電子嗶聲。
- 10 毫秒升餘弦淡入，開頭振幅為 0。之後整段指數衰減，最後一個取樣剛好是 0，
  所以頭尾都不會爆音。
- 峰值 -18 dBFS（done 再低 6 dB，是 -24 dBFS），音量交給系統決定。

用法：python3 scripts/make_sounds.py [--out 資料夾]
產生後會讀回檔案檢查規格，任何一項不符就以非 0 結束。
"""
import argparse
import math
from pathlib import Path
import struct
import sys
import wave

RATE = 48000
FULL_SCALE = 32767
ATTACK = 0.010           # 淡入 10 毫秒
HARMONIC = 0.20          # 二次諧波起始比例（相對基音）
HARMONIC_TAU = 0.030     # 二次諧波的衰減時間常數（秒）
DEFAULT_OUT = Path(__file__).resolve().parents[1] / 'assets' / 'sounds'


def dbfs(level):
    return 10 ** (level / 20)


def samples_for(milliseconds):
    return round(RATE * milliseconds / 1000)


def decay(progress, steepness):
    """指數淡出：progress 從 0 走到 1，輸出從 1 落到剛好 0。

    把 exp(-k*u) 平移再縮放，讓終點精確歸零，同時保留指數的衰減形狀。
    """
    return (math.exp(-steepness * progress) - math.exp(-steepness)) / (1 - math.exp(-steepness))


def constant(hz):
    return lambda progress: hz


def glide(start_hz, end_hz, settled_at):
    """音高由 start_hz 滑向 end_hz：先快後慢，進度到 settled_at 時落定。

    頻率以比例內插（音程上等速），相位用累加得到，所以滑音過程沒有斷點。
    """
    def pitch(progress):
        s = min(progress / settled_at, 1.0)
        return start_hz * (end_hz / start_hz) ** (1 - (1 - s) ** 2)
    return pitch


def voice(length, pitch, gain, steepness):
    """一個音：基音加少量二次諧波，10 毫秒淡入，之後整段指數衰減，最後一個取樣為 0。"""
    last = length - 1
    end = last / RATE
    phase = 0.0
    out = []
    for i in range(length):
        t = i / RATE
        rise = 0.5 - 0.5 * math.cos(math.pi * t / ATTACK) if t < ATTACK else 1.0
        fall = decay((t - ATTACK) / (end - ATTACK), steepness) if t > ATTACK else 1.0
        tone = math.sin(phase) + HARMONIC * math.exp(-t / HARMONIC_TAU) * math.sin(2 * phase)
        out.append(gain * rise * fall * tone)
        phase += 2 * math.pi * pitch(i / last) / RATE
    return out


def mix(parts):
    """parts 是 [(起點毫秒, 取樣)]，疊成同一條。"""
    total = max(samples_for(start) + len(samples) for start, samples in parts)
    buffer = [0.0] * total
    for start, samples in parts:
        offset = samples_for(start)
        for i, value in enumerate(samples):
            buffer[offset + i] += value
    return buffer


# 每個音效：名稱 -> (峰值 dBFS, 最高音高 Hz, 產生函式)。最高音高只用在爆音檢查。
def make_start():
    """兩個上行短音，587 Hz 接 880 Hz（純五度），每個約 70 毫秒，第二個稍響，總長 168 毫秒。"""
    return mix([
        (0, voice(samples_for(88), constant(587.0), 0.72, 4.0)),
        (70, voice(samples_for(98), constant(880.0), 1.0, 4.0)),
    ])


def make_stop():
    """一個下行短音，880 Hz 滑到 587 Hz，總長 150 毫秒。"""
    return voice(samples_for(150), glide(880.0, 587.0, 0.7), 1.0, 3.5)


def make_done():
    """很短很輕的單音，1175 Hz。音身約 80 毫秒衰減到 -20 dB，整體 140 毫秒歸零，峰值比其他低 6 dB。"""
    return voice(samples_for(140), constant(1175.0), 1.0, 4.0)


SOUNDS = {
    'start': (-18.0, 880.0, make_start),
    'stop': (-18.0, 880.0, make_stop),
    'done': (-24.0, 1175.0, make_done),
}


def write_wav(path, floats, peak_dbfs):
    scale = dbfs(peak_dbfs) * FULL_SCALE / max(abs(v) for v in floats)
    ints = [round(v * scale) for v in floats]
    with wave.open(str(path), 'wb') as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(RATE)
        handle.writeframes(struct.pack('<%dh' % len(ints), *ints))


def inspect(path, peak_dbfs, top_hz):
    """讀回檔案，回傳 (摘要文字, 不符規格的項目清單)。"""
    with wave.open(str(path), 'rb') as handle:
        channels, width, rate, frames = handle.getnchannels(), handle.getsampwidth(), handle.getframerate(), handle.getnframes()
        data = handle.readframes(frames)
    samples = struct.unpack('<%dh' % frames, data)
    peak = max(abs(s) for s in samples)
    peak_db = 20 * math.log10(peak / FULL_SCALE)
    milliseconds = 1000 * frames / rate
    step = max(abs(b - a) for a, b in zip(samples, samples[1:]))
    # 帶限波形的最大斜率；超過就代表有不連續的跳點（爆音）。
    step_limit = peak * 2 * math.pi * top_hz * (1 + 2 * HARMONIC) / rate
    problems = []
    if (channels, width, rate) != (1, 2, RATE):
        problems.append('格式不是 48000 Hz／16-bit／單聲道')
    if not 120 <= milliseconds <= 200:
        problems.append('長度不在 120 到 200 毫秒')
    if abs(peak_db - peak_dbfs) > 0.1:
        problems.append('峰值偏離 %.0f dBFS' % peak_dbfs)
    if samples[0] != 0 or samples[-1] != 0:
        problems.append('頭或尾不是 0')
    if step > step_limit:
        problems.append('相鄰取樣跳動過大，可能爆音')
    summary = '%-9s %6.1f 毫秒  峰值 %6.2f dBFS  頭/尾 %d/%d  最大跳動 %d（上限 %d）' % (
        path.name, milliseconds, peak_db, samples[0], samples[-1], step, step_limit)
    return summary, problems


def main():
    parser = argparse.ArgumentParser(description='產生原聲的提示音。')
    parser.add_argument('--out', type=Path, default=DEFAULT_OUT, help='輸出資料夾，預設 assets/sounds')
    out = parser.parse_args().out
    out.mkdir(parents=True, exist_ok=True)
    failed = False
    for name, (peak_dbfs, top_hz, build) in SOUNDS.items():
        path = out / (name + '.wav')
        write_wav(path, build(), peak_dbfs)
        summary, problems = inspect(path, peak_dbfs, top_hz)
        print(summary + ('  OK' if not problems else '  不符：' + '、'.join(problems)))
        failed = failed or bool(problems)
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
