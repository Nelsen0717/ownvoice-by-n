"""錄音幾乎沒有聲音時，直接說「沒有聽到」，不送進辨識器。

Whisper 類模型拿到安靜房間的錄音，會憑訓練資料腦補出字幕、歌曲版權或多國語言亂碼；
而且這種片段的 no_speech_prob 常常是 0、壓縮比也正常，只靠文字層抓不到。
量測依據（2026-10-31，MacBook Pro 內建麥克風）：
  按住 fn 不說話 3 秒：峰值 −40 dBFS、最響的 0.3 秒窗 RMS −51 dBFS
  真人口述 32 段：最響窗 RMS 介於 −37.6 與 −16.8 dBFS，峰值 −24.7 到 −0.9 dBFS
門檻取 −45 dBFS：離最安靜的真人口述還有 7 dB，離靜音錄音 6 dB（33 段一起校準，只有靜音那段被擋）。
−45 到 −40 之間算「很小聲」，辨識結果再多過一道信心檢查（見 asr_guard）；這台 Mac 的真人口述全在 −40 以上。
"""
import math

WINDOW_SECONDS = 0.3
HOP_SECONDS = 0.1
SILENCE_RMS_DBFS = -45.0
QUIET_RMS_DBFS = -40.0
NOTHING_HEARD_MESSAGE = "沒有聽到聲音，請靠近麥克風再說一次"


def _dbfs(value):
    return round(20 * math.log10(max(float(value), 1e-9)), 1)


def speech_energy(audio, sample_rate=16000):
    """回傳錄音的能量摘要；silent 為真代表整段都沒有可辨識的聲音。"""
    import numpy as np
    audio = np.asarray(audio, dtype=np.float64).reshape(-1)
    samples = len(audio)
    window = max(1, int(round(sample_rate * WINDOW_SECONDS)))
    hop = max(1, int(round(sample_rate * HOP_SECONDS)))
    peak = float(np.max(np.abs(audio))) if samples else 0.0
    levels = []
    for start in range(0, samples, hop):
        frame = audio[start:start + window]
        if not len(frame) or (len(frame) < window // 2 and levels):
            break
        levels.append(float(np.sqrt(np.mean(frame * frame))))
    if not levels:
        levels = [0.0]
    rms_max = _dbfs(max(levels))
    loud = sum(1 for level in levels if _dbfs(level) > SILENCE_RMS_DBFS)
    return {
        "peak_dbfs": _dbfs(peak),
        "rms_max_dbfs": rms_max,
        "rms_median_dbfs": _dbfs(sorted(levels)[len(levels) // 2]),
        "windows": len(levels),
        "loud_windows": loud,
        "window_seconds": WINDOW_SECONDS,
        "silent": rms_max < SILENCE_RMS_DBFS,
        "quiet": rms_max < QUIET_RMS_DBFS,
        "threshold_dbfs": SILENCE_RMS_DBFS,
    }


def require_speech(audio, sample_rate=16000):
    """整段都沒有聲音就直接丟「沒有聽到聲音」，App 會當成輕提示、不留紀錄。"""
    energy = speech_energy(audio, sample_rate)
    if energy["silent"]:
        raise ValueError(NOTHING_HEARD_MESSAGE)
    return energy
