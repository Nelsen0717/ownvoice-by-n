"""Conservative ASR-only tail handling. Never edits recordings or speech gaps."""


def trim_quiet_tail(audio, sample_rate=16000):
    """Omit an extra near-silent decode window, retaining 400 ms of post-roll.

    Whisper can decode a tiny extra 30-second window as unrelated text. Both
    an absolute RMS and peak ceiling must pass; normal room noise and quiet
    speech above either ceiling remain. This is not a general-purpose VAD.
    Leading/internal samples and timing offsets are untouched for VoiceBank.
    """
    import numpy as np
    audio = np.asarray(audio)
    samples = len(audio)
    if audio.ndim != 1 or not samples or sample_rate <= 0 or not np.isfinite(audio).all():
        raise ValueError('ASR audio must be finite, nonempty and mono')
    hop = max(1, round(sample_rate * .02))
    last = samples
    for end in range(samples, 0, -hop):
        start = max(0, end-hop)
        frame = audio[start:end].astype(np.float64)
        if np.sqrt(np.mean(frame * frame)) > 10 ** (-65 / 20) or np.max(np.abs(frame)) > 10 ** (-55 / 20):
            break
        last = start
    # All-near-silent input is left to the existing no-audio policy; this
    # function must never fabricate an empty ASR input or claim speech absence.
    end = samples if last == 0 else min(samples, last + round(sample_rate * .4))
    if samples-last < round(sample_rate * .8):
        end = samples
    # Only change input when this removes an entire 30-second decode window.
    # Trimming within the same padded window buys no work reduction and can
    # perturb otherwise unchanged recognition on an ambiguous short recording.
    window = 30 * sample_rate
    if (samples + window-1) // window == (end + window-1) // window:
        end = samples
    return audio[:end], {'method': 'near_silent_tail_only',
                         'input_seconds': samples/sample_rate,
                         'asr_seconds': end/sample_rate,
                         'removed_tail_seconds': (samples-end)/sample_rate,
                         'timestamp_offset_seconds': 0}
