"""個人設定：每位使用者自己的字庫與偏好，放在資料目錄，不放在程式裡。

資料目錄預設是 ~/Library/Application Support/OwnVoice（OWNVOICE_DATA_DIR 可改）。
這裡有兩個檔，格式寫在 docs/PERSONAL_SETTINGS.md：

- vocabulary.local.json：自己加的名稱與固定替換。早期版本放在專案的
  config/vocabulary.local.json；migrate_legacy_vocabulary() 把它一次性搬過來。
- personal-profile.json：其他個人偏好（排在內建字庫位置的名稱、辨識近音名稱、
  寫作範例資料夾、模型清單覆蓋檔）。沒有這個檔＝全部關閉，不讀任何外部資料夾。

只用標準函式庫：唯讀的 mcp_server.py 也用這支判斷該讀哪個檔。
判斷邏輯留在這一層（Python），App 外殼不重寫一份。
"""
import json
import os
import re
from datetime import datetime, timezone
from pathlib import Path

PROFILE_NAME = 'personal-profile.json'
PROFILE_FORMAT = 'ownvoice.personal-profile'
PROFILE_VERSION = 1
VOCABULARY_NAME = 'vocabulary.local.json'
LEGACY_VOCABULARY = Path('config') / VOCABULARY_NAME
BACKUP_DIR = 'backups'


def vocabulary_path(data_dir):
    return Path(data_dir).expanduser() / VOCABULARY_NAME


def legacy_vocabulary_path(root):
    return Path(root) / LEGACY_VOCABULARY


def profile_path(data_dir):
    return Path(data_dir).expanduser() / PROFILE_NAME


def _same_file(a, b):
    try:
        return a.resolve() == b.resolve()
    except OSError:
        return False


def _legacy_is_regular(legacy):
    return legacy.is_file() and not legacy.is_symlink()


def _newer_than(a, b):
    try:
        return a.stat().st_mtime > b.stat().st_mtime
    except OSError:
        return False


def read_vocabulary_path(legacy, data_dir):
    """該讀哪一份個人字庫（只決定路徑，不寫任何東西）。

    - 資料目錄有就讀資料目錄的。
    - 例外：舊位置是一般檔案而且比較新（搬家後又被舊版引擎寫過），讀舊位置，
      等下一次搬移步驟把它收回資料目錄。這樣舊版引擎寫的字不會看起來消失。
    - 資料目錄沒有、舊位置有（檔案或連結）就讀舊位置。
    """
    current = vocabulary_path(data_dir)
    legacy = Path(legacy)
    if current.is_file():
        if _legacy_is_regular(legacy) and not _same_file(legacy, current) and _newer_than(legacy, current) \
                and legacy.read_bytes() != current.read_bytes():
            return legacy
        return current
    if legacy.is_file():
        return legacy
    return current


def _private_dir(path):
    path.mkdir(parents=True, exist_ok=True, mode=0o700)
    return path


def _write_bytes_atomic(path, payload, mode=0o600):
    tmp = path.with_name(path.name + '.tmp')
    with open(tmp, 'wb') as handle:
        handle.write(payload)
        handle.flush()
        os.fsync(handle.fileno())
    os.chmod(tmp, mode)
    tmp.replace(path)


def _backup(data_dir, label, payload):
    folder = _private_dir(Path(data_dir).expanduser() / BACKUP_DIR)
    stamp = datetime.now(timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
    path = folder / f'vocabulary.local.{label}-{stamp}.json'
    _write_bytes_atomic(path, payload)
    if path.read_bytes() != payload:
        raise OSError('備份寫入後讀回不一致')
    return path


def _link_legacy(legacy, current):
    """舊位置換成指向資料目錄的連結：舊版引擎照樣讀得到同一份字庫。

    先建好暫存連結再原子替換，舊位置在任何時刻都存在（檔案或連結）。"""
    tmp = legacy.with_name(legacy.name + '.migrating-link')
    if tmp.is_symlink() or tmp.exists():
        tmp.unlink()
    os.symlink(Path(os.path.abspath(current)), tmp)
    os.replace(tmp, legacy)


def migrate_legacy_vocabulary(legacy, data_dir, link=True):
    """把舊位置的個人字庫搬到資料目錄。可以重複執行，結果相同。

    只在舊位置是「一般檔案」時才動它；舊位置是連結（例如開發用副本連到正式檔）
    一律不改連結本身，只在資料目錄還沒有字庫時複製一份內容過來。
    順序：寫新檔並讀回比對 → 備份舊檔 → 舊位置換成連結。任何一步失敗，
    舊檔都還在原位，引擎照樣讀得到（read_vocabulary_path 會退回舊位置）。

    link=False：只複製、不碰舊位置（引擎加字時用）。舊位置換成連結只在明確的搬家步驟做，
    免得測試或別的資料目錄把專案裡的舊檔換成指向暫存資料夾的連結。
    """
    legacy, data_dir = Path(legacy), Path(data_dir).expanduser()
    current = vocabulary_path(data_dir)
    report = {'legacy': str(legacy), 'current': str(current), 'copied': False,
              'adopted_newer_legacy': False, 'backup': None, 'linked': False, 'warning': None}
    if not legacy.is_file():
        return report
    if not _legacy_is_regular(legacy):
        if not current.is_file() and not _same_file(legacy, current):
            payload = legacy.read_bytes()
            json.loads(payload)
            _private_dir(data_dir)
            _write_bytes_atomic(current, payload)
            report['copied'] = True
        return report
    payload = legacy.read_bytes()
    json.loads(payload)  # 壞掉的舊檔不搬，原地保留
    _private_dir(data_dir)
    wrote = False
    if current.is_file():
        existing = current.read_bytes()
        if existing != payload and _newer_than(legacy, current):
            # 搬家後舊版引擎又寫了舊位置：以較新的為準，資料目錄原本那份先備份。
            report['backup_of_current'] = str(_backup(data_dir, 'replaced', existing))
            _write_bytes_atomic(current, payload)
            report['adopted_newer_legacy'] = wrote = True
    else:
        _write_bytes_atomic(current, payload)
        report['copied'] = wrote = True
    if wrote and current.read_bytes() != payload:
        raise OSError('新位置寫入後讀回不一致，舊檔保留不動')
    json.loads(current.read_bytes())
    if not link:
        if wrote:
            report['backup'] = str(_backup(data_dir, 'legacy', payload))
        return report
    report['backup'] = str(_backup(data_dir, 'legacy', payload))
    try:
        _link_legacy(legacy, current)
        report['linked'] = True
    except OSError as error:
        report['warning'] = f'舊位置沒有換成連結（{type(error).__name__}），內容已在資料目錄'
    return report


def _string_list(value):
    return [item for item in value if isinstance(item, str) and item.strip()] if isinstance(value, list) else []


def load_profile(data_dir):
    """讀 personal-profile.json。沒有檔、壞掉或版本較新時，一律當成「全部關閉」。"""
    empty = {'builtin_rank_terms': [], 'name_candidates': [], 'writing_reference': None,
             'model_roles_overlay': None, 'my_name': None, 'recognize_voices': True, 'meeting_auto_title': None, 'warnings': []}
    path = profile_path(data_dir)
    if not path.is_file():
        return empty
    try:
        raw = json.loads(path.read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return {**empty, 'warnings': ['個人設定檔無法讀取，已略過']}
    if not isinstance(raw, dict) or raw.get('format') != PROFILE_FORMAT:
        return {**empty, 'warnings': ['個人設定檔格式不符，已略過']}
    if not isinstance(raw.get('version'), int) or raw['version'] > PROFILE_VERSION:
        return {**empty, 'warnings': ['個人設定檔是較新版本，這版原聲看不懂，已略過']}
    vocabulary = raw.get('vocabulary') if isinstance(raw.get('vocabulary'), dict) else {}
    candidates = []
    for row in vocabulary.get('name_candidates') or []:
        if isinstance(row, dict) and isinstance(row.get('heard'), str) and isinstance(row.get('name'), str) \
                and row['heard'].strip() and row['name'].strip():
            description = row.get('description') if isinstance(row.get('description'), str) else ''
            candidates.append({'heard': row['heard'], 'name': row['name'], 'description': description})
    writing = raw.get('writing_reference')
    reference = None
    if isinstance(writing, dict) and isinstance(writing.get('folder'), str) and writing['folder'].strip():
        files = []
        for row in writing.get('files') or []:
            if not isinstance(row, dict) or not isinstance(row.get('path'), str):
                continue
            relative = row['path']
            if Path(relative).is_absolute() or '..' in Path(relative).parts:
                continue
            section = row.get('section') if isinstance(row.get('section'), dict) else None
            if section and not (isinstance(section.get('start'), str) and section['start']):
                section = None
            files.append({'path': relative, 'title': row.get('title') if isinstance(row.get('title'), str) else '',
                          'scope': row.get('scope') if isinstance(row.get('scope'), str) else '寫作範例',
                          'section': section})
        reference = {'folder': writing['folder'], 'files': files}
    overlay = raw.get('model_roles_overlay')
    # 會議記錄：「我的名字」顯示在記錄上（沒設就寫「我」）；recognize_voices=false 就不靠聲音認人
    meeting = raw.get('meeting') if isinstance(raw.get('meeting'), dict) else {}
    my_name = meeting.get('my_name')
    my_name = my_name.strip()[:40] if isinstance(my_name, str) and my_name.strip() else None
    return {'builtin_rank_terms': _string_list(vocabulary.get('builtin_rank_terms')),
            'name_candidates': candidates, 'writing_reference': reference,
            'model_roles_overlay': overlay if isinstance(overlay, str) and overlay.strip() else None,
            'my_name': my_name, 'recognize_voices': meeting.get('recognize_voices') is not False,
            'meeting_auto_title': meeting.get('auto_title') if isinstance(meeting.get('auto_title'), bool) else None,
            'warnings': []}


def write_profile(data_dir, profile):
    """寫 personal-profile.json（暫存檔再替換）。已有檔就不覆寫，回傳 False。"""
    path = profile_path(data_dir)
    if path.exists():
        return False
    _private_dir(path.parent)
    document = {'format': PROFILE_FORMAT, 'version': PROFILE_VERSION, **profile}
    _write_bytes_atomic(path, (json.dumps(document, ensure_ascii=False, indent=2) + '\n').encode('utf-8'))
    load = load_profile(data_dir)
    if load['warnings']:
        raise ValueError('寫入的個人設定讀不回來')
    return True


def section_pattern(section):
    end = section.get('end')
    tail = rf'(?=^{re.escape(end)}|\Z)' if isinstance(end, str) and end else r'\Z'
    return rf'(?ms)^{re.escape(section["start"])}.*?{tail}'
