"""Read-only, bounded index of screened recordings containing reading examples.

Transcript matches find listening material. They never verify pronunciation,
identify a speaker, train a model, or approve a personal pronunciation rule.
"""
import json
import math
import os
from pathlib import Path
import re
import stat

from voice_bank import MAX_CLIPS, MAX_REJECTIONS, REASONS

MAX_CASES = 128
MAX_ITEMS = 32
MAX_EVIDENCE = 3


def _finite(value):
    return type(value) in (float, int) and math.isfinite(value)


def _bounded_json(path, max_bytes):
    """Read one regular JSON file, including safely rejecting FIFOs/symlinks."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, 'rb') as handle:
        info = os.fstat(handle.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_size > max_bytes:
            raise ValueError('Unsafe or oversized index')
        raw = handle.read(max_bytes + 1)
    if len(raw) > max_bytes:
        raise ValueError('Oversized index')
    def unique(pairs):
        result = {}
        for key, value in pairs:
            if key in result:
                raise ValueError('Duplicate index key')
            result[key] = value
        return result
    return json.loads(raw, object_pairs_hook=unique)


def _text(value, limit, empty=False):
    return isinstance(value, str) and len(value) <= limit and (empty or bool(value.strip()))


def _matches(pattern, text):
    # ASR casing is not pronunciation evidence. English names may touch Chinese
    # characters, but must not match inside another ASCII word or identifier.
    if re.fullmatch(r'[A-Za-z][A-Za-z0-9_-]*', pattern):
        return re.search(r'(?<![A-Za-z0-9_])' + re.escape(pattern) +
                         r'(?![A-Za-z0-9_])', text, re.IGNORECASE | re.ASCII) is not None
    return pattern in text


def _regular_under(path, root):
    """Check metadata only; do not open/decode/hash any audio or follow links."""
    if not isinstance(path, str):
        return False
    candidate = Path(path)
    try:
        relative = candidate.relative_to(root)
        if not candidate.is_absolute() or not relative.parts or '..' in relative.parts:
            return False
        current = root
        if not stat.S_ISDIR(current.lstat().st_mode):
            return False
        for part in relative.parts[:-1]:
            current /= part
            if not stat.S_ISDIR(current.lstat().st_mode):
                return False
        return stat.S_ISREG(candidate.lstat().st_mode)
    except (ValueError, OSError):
        return False


class PronunciationObservations:
    def __init__(self, data_dir, catalog_path):
        self.data_dir = Path(data_dir).expanduser().absolute()
        self.bank_root = self.data_dir/'voice-bank'
        self.clips_root = self.bank_root/'clips'
        self.catalog = Path(catalog_path)
        self.bank_index_safe = False

    def _catalog(self):
        if self.catalog.parent.is_symlink():
            raise ValueError('Unsafe catalog directory')
        data = _bounded_json(self.catalog, 256 * 1024)
        if data is None:
            return None
        if not isinstance(data, dict) or type(data.get('schema_version')) is not int or data['schema_version'] != 1:
            raise ValueError('Invalid catalog schema')
        sources, cases = data.get('sources'), data.get('cases')
        if not isinstance(sources, list) or len(sources) > 128 or not isinstance(cases, list) or len(cases) > MAX_CASES:
            raise ValueError('Catalog exceeds bounds')
        source_ids = set()
        for source in sources:
            if not isinstance(source, dict) or not _text(source.get('id'), 64) or source['id'] in source_ids:
                raise ValueError('Invalid source id')
            source_ids.add(source['id'])
        ids, validated = set(), []
        for row in cases:
            if not isinstance(row, dict) or row.get('automation') != 'observe_only':
                raise ValueError('Only observation catalogs are supported')
            if not all(_text(row.get(key), limit) for key, limit in (('id', 64), ('category', 64), ('pattern', 32), ('example', 300))):
                raise ValueError('Invalid catalog case')
            if row['id'] in ids:
                raise ValueError('Duplicate case id')
            readings, references = row.get('readings'), row.get('source_ids')
            if not isinstance(readings, list) or len(readings) > 8 or not isinstance(references, list) or not 1 <= len(references) <= 16:
                raise ValueError('Invalid readings or references')
            if not all(isinstance(value, str) and value in source_ids for value in references):
                raise ValueError('Unknown catalog reference')
            if not all(isinstance(value, dict) and _text(value.get('zhuyin'), 120) and _text(value.get('scope'), 300) for value in readings):
                raise ValueError('Invalid reading target')
            ids.add(row['id'])
            validated.append(row)
        return validated

    def _clips(self):
        # Mirror VoiceBank's bounded schema/source/id validation, then tighten
        # returned playback paths to its own deterministic files. No lock or
        # cleanup here: atomic manifest publication gives a read-only snapshot.
        for directory in (self.data_dir, self.bank_root, self.clips_root):
            if directory.is_symlink():
                raise ValueError('Unsafe bank directory')
        record = _bounded_json(self.bank_root/'manifest.json', 2 * 1024 * 1024)
        if record is None:
            return [], 0
        if not isinstance(record, dict) or type(record.get('schema_version')) is not int or record['schema_version'] != 1:
            raise ValueError('Invalid bank schema')
        clips, rejected = record.get('clips'), record.get('rejections')
        if not isinstance(clips, list) or len(clips) > MAX_CLIPS or not isinstance(rejected, list) or len(rejected) > MAX_REJECTIONS:
            raise ValueError('Invalid bank size')
        for row in clips + rejected:
            if not isinstance(row, dict) or not isinstance(row.get('source_id'), str) or not re.fullmatch(r'[A-Za-z0-9_-]{1,128}', row['source_id']) or not isinstance(row.get('original_path'), str) or not Path(row['original_path']).is_absolute():
                raise ValueError('Invalid bank source')
        ids, result, skipped = set(), [], 0
        for row in clips:
            identifier, duration = row.get('id'), row.get('duration_seconds')
            if not isinstance(identifier, str) or not re.fullmatch(r'[a-f0-9]{24}', identifier) or identifier in ids or not _finite(duration) or not 0 < duration <= 20:
                raise ValueError('Invalid bank clip')
            ids.add(identifier)
            expected = self.clips_root/f'{identifier}.wav'
            metrics = row.get('metrics')
            safe = row.get('source') in ('microphone', 'voice_seed') and row.get('path') == str(expected)
            safe = safe and _regular_under(str(expected), self.clips_root) and _regular_under(row['original_path'], self.data_dir/'recordings')
            safe = safe and _text(row.get('text'), 1000) and _text(row.get('created'), 64)
            safe = safe and isinstance(row.get('reasons'), list) and REASONS['screened'] in row['reasons']
            # Reuse the bank's acoustic/confidence cutoffs; still metadata-only,
            # never a claim that the speaker or the tone is verified.
            safe = safe and isinstance(metrics, dict) and all(_finite(metrics.get(key)) for key in ('min_avg_logprob', 'max_no_speech_prob', 'max_compression_ratio', 'rms_dbfs', 'peak_dbfs', 'clipped_fraction', 'pause_fraction', 'longest_pause_seconds'))
            if safe:
                safe = (duration >= 5 and metrics['min_avg_logprob'] >= -1 and metrics['max_no_speech_prob'] <= .35
                        and metrics['max_compression_ratio'] <= 2.4 and metrics['rms_dbfs'] >= -48
                        and metrics['peak_dbfs'] >= -42 and 0 <= metrics['clipped_fraction'] <= .001
                        and 0 <= metrics['pause_fraction'] <= .45 and 0 <= metrics['longest_pause_seconds'] <= 2)
            if safe:
                result.append(row)
            else:
                skipped += 1
        return result, skipped

    def status(self):
        result = {'available': False, 'catalog_cases': 0, 'matched_cases': 0, 'total_evidence': 0,
                  'items': [], 'state': 'observed_not_verified', 'tone_verified': False,
                  'note': '只從轉寫找到可試聽素材；文字可能辨識錯誤，尚未驗證本人讀音，也未訓練模型'}
        self.bank_index_safe = False
        try:
            clips, skipped = self._clips()
            self.bank_index_safe = True
        except (OSError, ValueError, TypeError, RecursionError):
            return {**result, 'warning': '聲音素材索引無法安全讀取，暫不整理讀法素材'}
        try:
            cases = self._catalog()
        except (OSError, ValueError, TypeError, RecursionError):
            return {**result, 'warning': '讀法目錄無法安全讀取，暫不整理讀法素材'}
        if cases is None:
            return {**result, 'warning': '尚未提供讀法目錄，暫無讀法素材索引'}
        result['catalog_cases'] = len(cases)
        items, evidence_ids = [], set()
        for case in cases:
            # Literal CJK phrases / bounded English names, with no fuzzy match,
            # punctuation removal or pronunciation inference from ASR spelling.
            matching = [row for row in clips if _matches(case['pattern'], row['text'])]
            if not matching:
                continue
            matching.sort(key=lambda row: (row['created'], row['id']), reverse=True)
            evidence_ids.update(row['id'] for row in matching)
            latest = matching[0]
            items.append({'id': case['id'], 'word': case['pattern'], 'category': case['category'],
                'source_count': len({row['source_id'] for row in matching}), 'clip_count': len(matching),
                'duration_seconds': round(sum(row['duration_seconds'] for row in matching), 3),
                'latest_clip_id': latest['id'], 'latest_audio_path': latest['path'],
                'example': case['example'], 'reading_targets': list(dict.fromkeys(row['zhuyin'] for row in case['readings'])),
                'readings': [{key: row[key] for key in ('zhuyin', 'scope')} for row in case['readings']],
                'catalog_source_ids': list(dict.fromkeys(case['source_ids'])),
                'state': 'observed_not_verified', 'evidence': [
                    {key: row[key] for key in ('id', 'source_id', 'path', 'duration_seconds', 'created')}
                    for row in matching[:MAX_EVIDENCE]]})
        result.update(available=True, matched_cases=len(items), total_evidence=len(evidence_ids),
                      total_seconds=round(sum(row['duration_seconds'] for row in clips if row['id'] in evidence_ids), 3),
                      items=items[:MAX_ITEMS], items_truncated=len(items) > MAX_ITEMS)
        if skipped:
            result['warning'] = f'{skipped} 段素材已移除、路徑不安全或不符合初篩條件，未列入讀法素材'
        return result
