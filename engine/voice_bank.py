"""Bounded, opt-in local recordings. Acoustic screening is not speaker verification."""
from contextlib import contextmanager
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import math
import os
from pathlib import Path
import re
import uuid
from text_rules import traditional

MAX_CLIPS = 120
MAX_SECONDS = 1800
MAX_REJECTIONS = 200
MAX_RECOVERY_ENTRIES = 512
REASONS = {
    "outside_recordings": "只收本機 recordings 內的原始錄音",
    "invalid_source": "來源必須是 microphone 或 voice_seed，並附有效 source_id",
    "duplicate": "同一份錄音已收錄，不重複累積",
    "source_id_conflict": "此來源編號已對應另一份錄音",
    "missing_segments": "沒有可對照的逐段時間與辨識信心",
    "invalid_segment": "段落時間、文字或辨識信心不完整",
    "short": "完整段落未達 5 秒",
    "long": "單一完整段落超過 20 秒，未強行切斷",
    "low_confidence": "這段辨識信心偏低",
    "no_speech": "這段可能包含過多人聲以外內容",
    "repetitive": "這段辨識有過度重複的跡象",
    "quiet": "這段聲音過小，暫不收錄",
    "clipping": "這段聲音有明顯削波",
    "pauses": "這段停頓比例或連續靜音過長",
    "capacity": "素材庫已達 120 段或 30 分鐘上限，本段未另存",
    "screened": "聲學初篩通過，尚未驗證說話人或本人相似度",
}


def audio_levels(audio):
    import numpy as np
    data = np.asarray(audio, dtype=np.float64).reshape(-1)
    if not data.size or not np.isfinite(data).all():
        raise ValueError("音訊沒有有效 samples")
    rms = float(np.sqrt(np.mean(data ** 2)))
    peak = float(np.max(np.abs(data)))
    return {"samples": int(data.size), "rms_dbfs": 20 * math.log10(max(rms, 1e-12)),
            "peak_dbfs": 20 * math.log10(max(peak, 1e-12)),
            "clipped_fraction": float(np.mean(np.abs(data) >= .995))}


def normalize_output(audio, target_dbfs=-22.0, peak_limit_dbfs=-1.0):
    """Playback gain only, never changes reference audio or trains a voice."""
    import numpy as np
    before = audio_levels(audio)
    if before["peak_dbfs"] <= -100:
        raise ValueError("沒有可正規化的聲音")
    gain = min(target_dbfs - before["rms_dbfs"], peak_limit_dbfs - before["peak_dbfs"])
    output = (np.asarray(audio, dtype=np.float64) * 10 ** (gain / 20)).astype(np.float32)
    return output, {"method": "linear_output_gain_only", "target_rms_dbfs": target_dbfs,
                    "peak_limit_dbfs": peak_limit_dbfs, "gain_db": gain,
                    "before": before, "after": audio_levels(output), "reference_modified": False}


def acoustic_metrics(audio, sample_rate):
    import numpy as np
    levels = audio_levels(audio)
    hop = max(1, int(sample_rate * .03))
    data = np.asarray(audio, dtype=np.float64)
    frames = [data[i:i + hop] for i in range(0, len(data), hop)]
    frame_db = np.array([20 * math.log10(max(float(np.sqrt(np.mean(frame ** 2))), 1e-12)) for frame in frames])
    threshold = max(-50.0, min(-30.0, levels["rms_dbfs"] - 12))
    quiet = frame_db < threshold
    longest = current = 0
    for silent in quiet:
        current = current + 1 if silent else 0
        longest = max(longest, current)
    return {**levels, "pause_fraction": float(np.mean(quiet)), "longest_pause_seconds": longest * hop / sample_rate,
            "pause_threshold_dbfs": threshold, "noise_floor_estimate_dbfs": float(np.percentile(frame_db, 10)),
            "energy_spread_db": float(np.percentile(frame_db, 90) - np.percentile(frame_db, 10)),
            "noise_estimate_method": "frame energy percentiles only; not measured SNR or single-speaker verification"}


def _finite(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


class VoiceBank:
    def __init__(self, data_dir):
        self.data_dir = Path(data_dir).expanduser().resolve()
        self.root = self.data_dir / "voice-bank"
        self.clips_dir = self.root / "clips"
        self.manifest = self.root / "manifest.json"

    @contextmanager
    def _locked(self):
        for directory in (self.root, self.clips_dir):
            if directory.is_symlink():
                raise ValueError("素材庫目錄不可為符號連結")
            directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            directory.chmod(0o700)
        lock = self.root / ".lock"
        fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

    def _read(self):
        # A missing manifest is the initial empty committed snapshot. A broken
        # symlink is not a missing manifest and must never authorize recovery.
        if self.manifest.is_symlink():
            raise ValueError("素材庫索引不可為符號連結")
        if not self.manifest.exists():
            return {"schema_version": 1, "clips": [], "rejections": []}
        if self.manifest.stat().st_size > 2 * 1024 * 1024:
            raise ValueError("素材庫索引不安全或過大")
        record = json.loads(self.manifest.read_text(encoding="utf-8"))
        if not isinstance(record, dict) or record.get("schema_version") != 1 or not isinstance(record.get("clips"), list) or not isinstance(record.get("rejections"), list):
            raise ValueError("素材庫索引格式不完整，保留資料等待修復")
        if len(record["clips"]) > 120 or len(record["rejections"]) > 200:
            raise ValueError("素材庫索引超出有界容量，保留資料等待修復")
        ids = set()
        for row in record["clips"] + record["rejections"]:
            if not isinstance(row, dict) or not isinstance(row.get("source_id"), str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", row["source_id"]) or not isinstance(row.get("original_path"), str) or not Path(row["original_path"]).is_absolute():
                raise ValueError("素材庫來源索引不完整，未執行檔案清理")
        for row in record["clips"]:
            identifier = row.get("id")
            if not isinstance(identifier, str) or not re.fullmatch(r"[a-f0-9]{24}", identifier) or identifier in ids or not _finite(row.get("duration_seconds")) or not 0 < row["duration_seconds"] <= 20:
                raise ValueError("素材庫片段索引不完整，未執行檔案清理")
            ids.add(identifier)
        return record

    def _recover_orphans(self, record):
        """Only run under the bank lock, after _read validated the snapshot.

        SIGTERM can interrupt between publishing a WAV and manifest commit.
        Reserved names identify our files; never recurse or follow symlinks.
        Unknown names/directories survive. A bounded scan prevents a damaged or
        externally populated directory from making status/curate unbounded.
        """
        referenced = {f"{row['id']}.wav" for row in record["clips"]}
        result = {"orphan_clips_removed": 0, "orphan_temporary_files_removed": 0,
                  "orphan_entries_examined": 0, "orphan_scan_incomplete": False}
        for directory in (self.clips_dir, self.root):
            with os.scandir(directory) as entries:
                for entry in entries:
                    if result["orphan_entries_examined"] >= MAX_RECOVERY_ENTRIES:
                        result["orphan_scan_incomplete"] = True
                        return result
                    result["orphan_entries_examined"] += 1
                    is_clip = directory == self.clips_dir and re.fullmatch(r"[a-f0-9]{24}\.wav", entry.name)
                    is_temp = re.fullmatch(r"\.[a-f0-9]{32}\.wav", entry.name) if directory == self.clips_dir else re.fullmatch(r"\.manifest-[a-f0-9]{32}\.json", entry.name)
                    if (not is_clip and not is_temp) or (is_clip and entry.name in referenced):
                        continue
                    # unlink removes a reserved-name symlink itself, never its
                    # target. Directories, devices and foreign names are ignored.
                    if not (entry.is_file(follow_symlinks=False) or entry.is_symlink()):
                        continue
                    Path(entry.path).unlink(missing_ok=True)
                    result["orphan_clips_removed" if is_clip else "orphan_temporary_files_removed"] += 1
        return result

    def _write(self, record):
        record["updated"] = datetime.now(timezone.utc).isoformat()
        record["rejections"] = record["rejections"][-MAX_REJECTIONS:]
        temporary = self.root / f".manifest-{uuid.uuid4().hex}.json"
        try:
            with temporary.open("x", encoding="utf-8") as handle:
                temporary.chmod(0o600)
                json.dump(record, handle, ensure_ascii=False, indent=2, allow_nan=False)
            os.replace(temporary, self.manifest)
        finally:
            temporary.unlink(missing_ok=True)

    @staticmethod
    def _summary(record):
        return {"clip_count": len(record["clips"]), "total_seconds": round(sum(row["duration_seconds"] for row in record["clips"]), 3),
                "limits": {"max_clips": MAX_CLIPS, "max_seconds": MAX_SECONDS, "max_rejections": MAX_REJECTIONS},
                "review_state": "acoustically_screened_only", "automatic_anchor_selection": False,
                "note": "僅本機聲學初篩；不代表單一說話人、本人音色通過或模型已訓練"}

    def status(self, include_clips=True):
        with self._locked():
            record = self._read()
            recovery = self._recover_orphans(record)
            reconciled = self._reconcile(record)
            if any(reconciled.values()):
                self._write(record)
        summary = self._summary(record)
        summary.update(recovery)
        summary["reconciled_missing_source_clips"] = reconciled["clips"]
        summary["reconciled_missing_source_rejections"] = reconciled["rejections"]
        if include_clips:
            summary.update(clips=record["clips"], rejections=record["rejections"], reason_labels=REASONS)
        return summary

    def curate(self, source_path, source_id, source, segments):
        """Caller must separately require curate_audio is literally True."""
        reply = {**self.status(include_clips=False), "requested": True, "accepted_count": 0, "rejected_count": 0, "clip_ids": [], "reasons": []}
        if reply["orphan_scan_incomplete"]:
            return {**reply, "reasons": ["素材庫清理已達單次掃描上限，本次不新增片段；請再次檢查素材庫"]}
        if source not in ("microphone", "voice_seed") or not isinstance(source_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", source_id):
            return {**reply, "reasons": [REASONS["invalid_source"]]}
        path = Path(source_path).expanduser().resolve()
        recordings = self.data_dir / "recordings"
        # Resolving both files and the parent cannot turn a symlinked recordings
        # directory into an authorization for an unrelated external directory.
        if recordings.is_symlink() or not path.is_relative_to(recordings) or not path.is_file():
            return {**reply, "reasons": [REASONS["outside_recordings"]]}
        if path.stat().st_size > 256 * 1024 * 1024:
            raise ValueError("素材原音超過 256 MB")
        with self._locked():
            record = self._read()
            recovery = self._recover_orphans(record)
            if recovery["orphan_scan_incomplete"]:
                return {**reply, **recovery, "reasons": ["素材庫清理已達單次掃描上限，本次不新增片段"]}
            source_hash = hashlib.sha256(path.read_bytes()).hexdigest()
            matching = [row for row in record["clips"] if row["source_sha256"] == source_hash]
            if matching:
                return {**reply, **self._summary(record), "reasons": [REASONS["duplicate"]], "duplicate_source_id": matching[0]["source_id"]}
            if any(row["source_id"] == source_id for row in record["clips"]):
                return {**reply, **self._summary(record), "reasons": [REASONS["source_id_conflict"]]}
            import numpy as np
            import soundfile as sf
            info = sf.info(str(path))
            if not 0 < info.duration <= 600:
                raise ValueError("素材錄音需在 10 分鐘內")
            audio, sr = sf.read(str(path), dtype="float32", always_2d=True)
            audio = audio.mean(axis=1)
            audio_levels(audio)
            created = datetime.now(timezone.utc).isoformat()

            def reject(reason, group=None):
                group = group or []
                entry = {"source_id": source_id, "source": source, "original_path": str(path),
                         "source_sha256": source_hash, "created": created, "reason": reason,
                         "message": REASONS[reason], "start": group[0]["start"] if group else None,
                         "end": group[-1]["end"] if group else None,
                         "raw_transcript": "".join(part["text"] for part in group)[:500]}
                record["rejections"].append(entry)
                reply["rejected_count"] += 1
                if REASONS[reason] not in reply["reasons"]:
                    reply["reasons"].append(REASONS[reason])

            groups, current, last_end = [], [], -1.0
            if not isinstance(segments, list) or not segments:
                reject("missing_segments")
                segments = []
            for segment in segments[:2000]:
                valid = isinstance(segment, dict) and all(_finite(segment.get(key)) for key in ("start", "end", "avg_logprob", "no_speech_prob", "compression_ratio"))
                valid = valid and isinstance(segment.get("text"), str) and bool(segment["text"].strip())
                valid = valid and 0 <= segment["start"] < segment["end"] <= info.duration + .05 and segment["start"] >= last_end - .05
                if not valid:
                    if current:
                        groups.append(current)
                        current = []
                    reject("invalid_segment")
                    continue
                segment = {key: segment[key] for key in ("start", "end", "avg_logprob", "no_speech_prob", "compression_ratio", "text")}
                segment["end"] = min(segment["end"], info.duration)
                segment["text"] = segment["text"][:2000]
                last_end = segment["end"]
                if current and (segment["end"] - current[0]["start"] > 20 or segment["start"] - current[-1]["end"] > .8):
                    groups.append(current)
                    current = []
                current.append(segment)
                span = current[-1]["end"] - current[0]["start"]
                if span >= 5 and (re.search(r"[。！？.!?]\s*$", segment["text"]) or span >= 12):
                    groups.append(current)
                    current = []
            if current:
                groups.append(current)
            pending_files = []
            try:
                for group in groups:
                    start, end = group[0]["start"], group[-1]["end"]
                    duration = end - start
                    if duration < 5:
                        reject("short", group)
                        continue
                    if duration > 20:
                        reject("long", group)
                        continue
                    confidence = {"min_avg_logprob": min(part["avg_logprob"] for part in group),
                                  "max_no_speech_prob": max(part["no_speech_prob"] for part in group),
                                  "max_compression_ratio": max(part["compression_ratio"] for part in group)}
                    reason = "low_confidence" if confidence["min_avg_logprob"] < -1 else "no_speech" if confidence["max_no_speech_prob"] > .35 else "repetitive" if confidence["max_compression_ratio"] > 2.4 else None
                    clip = audio[round(start * sr):round(end * sr)]
                    duration = len(clip) / sr
                    metrics = {**acoustic_metrics(clip, sr), **confidence}
                    reason = reason or ("quiet" if metrics["rms_dbfs"] < -48 or metrics["peak_dbfs"] < -42 else "clipping" if metrics["clipped_fraction"] > .001 else "pauses" if metrics["pause_fraction"] > .45 or metrics["longest_pause_seconds"] > 2 else None)
                    if reason:
                        reject(reason, group)
                        record["rejections"][-1]["metrics"] = metrics
                        continue
                    if len(record["clips"]) >= MAX_CLIPS or sum(row["duration_seconds"] for row in record["clips"]) + duration > MAX_SECONDS:
                        reject("capacity", group)
                        continue
                    identifier = hashlib.sha256(f"{source_hash}:{round(start * sr)}:{round(end * sr)}".encode()).hexdigest()[:24]
                    clip_path = self.clips_dir / f"{identifier}.wav"
                    if clip_path.exists() or clip_path.is_symlink():
                        raise ValueError("同名素材檔已存在但未在索引，保留待查")
                    temporary = self.clips_dir / f".{uuid.uuid4().hex}.wav"
                    try:
                        # FLOAT keeps the original decoded samples, including quiet audio.
                        sf.write(str(temporary), clip, sr, subtype="FLOAT")
                        temporary.chmod(0o600)
                        os.replace(temporary, clip_path)
                    finally:
                        temporary.unlink(missing_ok=True)
                    pending_files.append(clip_path)
                    score = max(0, min(100, 100 + confidence["min_avg_logprob"] * 20 - metrics["pause_fraction"] * 25 - max(0, -32 - metrics["rms_dbfs"]) * .7))
                    raw_text = "".join(part["text"] for part in group).strip()[:1000]
                    row = {"id": identifier, "path": str(clip_path), "text": traditional(raw_text), "raw_transcript": raw_text,
                           "duration_seconds": len(clip) / sr, "sample_rate": sr, "source_id": source_id, "source": source,
                           "original_path": str(path), "start": start, "end": end, "source_sha256": source_hash,
                           "sha256": hashlib.sha256(clip_path.read_bytes()).hexdigest(), "metrics": metrics,
                           "quality_score": round(score, 2), "quality_score_meaning": "acoustic heuristic only",
                           "reasons": [REASONS["screened"]], "created": created, "review_state": "unreviewed", "anchor_approved": False}
                    record["clips"].append(row)
                    reply["accepted_count"] += 1
                    reply["clip_ids"].append(identifier)
                if not path.is_file():
                    raise FileNotFoundError("錄音已取消或移除，本次衍生片段不保留")
                self._write(record)
            except Exception:
                for file in pending_files:
                    file.unlink(missing_ok=True)
                raise
            return {**reply, **self._summary(record)}

    def _delete_owned(self, rows):
        for row in rows:
            if not re.fullmatch(r"[a-f0-9]{24}", row.get("id", "")):
                raise ValueError("素材索引 id 不安全，未刪除")
        for row in rows:
            (self.clips_dir / f"{row['id']}.wav").unlink(missing_ok=True)

    def _reconcile(self, record):
        # Cancellation can remove a recording after ASR finished but before the
        # app saved its history row. Its derived clips must not survive forever.
        missing = {row["source_id"] for row in record["clips"] + record["rejections"] if not Path(row["original_path"]).is_file()}
        rows = [row for row in record["clips"] if row["source_id"] in missing]
        rejected_count = sum(row["source_id"] in missing for row in record["rejections"])
        self._delete_owned(rows)
        record["clips"] = [row for row in record["clips"] if row["source_id"] not in missing]
        record["rejections"] = [row for row in record["rejections"] if row["source_id"] not in missing]
        return {"clips": len(rows), "rejections": rejected_count}

    def forget_source(self, source_id):
        if not isinstance(source_id, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", source_id):
            raise ValueError("source_id 格式不正確")
        with self._locked():
            record = self._read()
            recovery = self._recover_orphans(record)
            rows = [row for row in record["clips"] if row["source_id"] == source_id]
            # Never follow manifest paths. Only deterministic filenames directly
            # owned by this bank may be unlinked; symlinks are unlinked, not followed.
            self._delete_owned(rows)
            record["clips"] = [row for row in record["clips"] if row["source_id"] != source_id]
            record["rejections"] = [row for row in record["rejections"] if row["source_id"] != source_id]
            self._write(record)
            return {"source_id": source_id, "deleted_clips": len(rows), "original_deleted": False, **self._summary(record), **recovery}
