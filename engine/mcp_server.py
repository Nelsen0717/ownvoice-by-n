#!/usr/bin/env python3
"""原聲 OwnVoice 給 AI 代理用的唯讀 MCP 伺服器（stdio）。

Claude Code、Codex 這類代理接上後，可以查到：最近的口述、字庫、語氣包、自動學到的詞。
只讀 ~/Library/Application Support/OwnVoice（環境變數 OWNVOICE_DATA_DIR 可改位置；個人字庫
vocabulary.local.json 與個人設定 personal-profile.json 也在這裡），以及內建的 config/vocabulary.json。
還沒搬家的舊版個人字庫（config/vocabulary.local.json）也讀得到，判斷方式跟引擎相同（personal.py）。
不寫任何檔案（連 .pyc 快取都不留）、不連網、不載入模型、不碰錄音檔。

只用標準函式庫，加上引擎裡同樣只用標準函式庫的 automatic_edits：
哪些詞「已生效」、哪些只是「候選」，由它判斷，這裡不重寫一份規則。

協定：每行一則 JSON-RPC 2.0 訊息（換行分隔）；客戶端若改用 Content-Length 標頭格式，
也照同一種格式回覆。

測試用：OWNVOICE_CONFIG_DIR 可指定字庫所在資料夾，預設是專案的 config/。
"""
import sys

# 唯讀：引擎模組載入時也不寫 __pycache__。要在載入任何引擎模組之前設定。
sys.dont_write_bytecode = True

import json
import math
import os
from pathlib import Path
import re
import traceback
from datetime import datetime, timedelta, timezone

SERVER_NAME = 'ownvoice'
SERVER_VERSION = '0.9.0'
DEFAULT_PROTOCOL = '2024-11-05'
PROJECT_ROOT = Path(__file__).resolve().parents[1]
ENGINE_DIR = Path(__file__).resolve().parent
DEFAULT_DATA_DIR = '~/Library/Application Support/OwnVoice'

APPLE_EPOCH = datetime(2001, 1, 1, tzinfo=timezone.utc)   # history.json 的 date 從這天起算（秒）
TAIPEI = timezone(timedelta(hours=8), 'Asia/Taipei')       # 台灣沒有日光節約時間，固定 +08:00
TIMEZONE_LABEL = 'Asia/Taipei (UTC+08:00)'

MAX_FILE_BYTES = 64 * 1024 * 1024
MAX_FRAME_BYTES = 32 * 1024 * 1024
RECENT_DEFAULT, RECENT_MAX = 10, 50
SEARCH_MAX = 20
MISSING = object()

# JSON 允許這幾個字元直接出現，但有些客戶端會把它們當換行切開，所以送出前一律跳脫。
LINE_SEPARATORS = (chr(0x2028), chr(0x2029), chr(0x85))

PRIVACY_NOTE = '內容是使用者的私人資料，只用來回應他的請求，不要轉貼或上傳到別處。'


class ToolError(Exception):
    """工具層的錯誤。用 isError 回給代理，讓它修正參數或換個做法。"""


class RpcError(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


# ---------------------------------------------------------------- 讀檔（全部唯讀）

def data_dir():
    return Path(os.environ.get('OWNVOICE_DATA_DIR') or DEFAULT_DATA_DIR).expanduser()


def config_dir():
    override = os.environ.get('OWNVOICE_CONFIG_DIR')
    return Path(override).expanduser() if override else PROJECT_ROOT / 'config'


def read_json(path):
    """讀一個 JSON 檔。檔案不存在回 MISSING；其他問題丟 ToolError。"""
    try:
        with open(path, 'rb') as handle:
            raw = handle.read(MAX_FILE_BYTES + 1)
    except FileNotFoundError:
        return MISSING
    except OSError as error:
        raise ToolError('無法讀取 %s：%s' % (path.name, error.strerror or error)) from None
    if len(raw) > MAX_FILE_BYTES:
        raise ToolError('%s 超過 %d MB，不讀取' % (path.name, MAX_FILE_BYTES // 2 ** 20))
    try:
        return json.loads(raw.decode('utf-8'))
    except (UnicodeDecodeError, ValueError):
        raise ToolError('%s 不是有效的 JSON（可能原聲剛好正在寫入，請稍後再試）' % path.name) from None


def unavailable(message):
    return {'available': False, 'message': message}


def load_history():
    data = read_json(data_dir() / 'history.json')
    if data is MISSING:
        return None
    if not isinstance(data, list):
        raise ToolError('history.json 的格式不是清單，無法讀取')
    return [entry for entry in data if isinstance(entry, dict)]


def text_of(entry, key):
    value = entry.get(key)
    return value if isinstance(value, str) else ''


def apple_time_to_iso(value):
    """Apple 參考時間（2001-01-01 UTC 起算的秒數）轉成台北時間的 ISO 8601；看不懂就回 None。"""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        return (APPLE_EPOCH + timedelta(seconds=value)).astimezone(TAIPEI).isoformat(timespec='seconds')
    except (OverflowError, ValueError):
        return None


def newest_first(entries):
    def key(entry):
        date = entry.get('date')
        usable = isinstance(date, (int, float)) and not isinstance(date, bool) and math.isfinite(date)
        return date if usable else float('-inf')
    return sorted(entries, key=key, reverse=True)


def present(entry, include_raw=False):
    item = {'id': entry.get('id'), 'time': apple_time_to_iso(entry.get('date')),
            'source': entry.get('source'), 'polished': text_of(entry, 'polished')}
    if include_raw:
        item['raw'] = text_of(entry, 'raw')
    return item


def vocabulary_key(term):
    # 與引擎 vocabulary.load_vocabulary 相同：英文詞不分大小寫、忽略空白。
    return re.sub(r'\s', '', term).casefold() if term.isascii() else term


def _personal_module():
    if str(ENGINE_DIR) not in sys.path:
        sys.path.insert(0, str(ENGINE_DIR))
    import personal
    return personal


def load_vocabulary_files():
    """回傳 (shipped, personal, warnings)。任何一份壞掉不影響另一份。"""
    warnings = []
    found = []
    personal = _personal_module()
    paths = (config_dir() / 'vocabulary.json',
             personal.read_vocabulary_path(config_dir() / 'vocabulary.local.json', data_dir()))
    for path in paths:
        name = path.name
        try:
            data = read_json(path)
        except ToolError as error:
            warnings.append(str(error))
            data = MISSING
        if data is not MISSING and not isinstance(data, dict):
            warnings.append('%s 的格式不是物件，已略過' % name)
            data = MISSING
        data = {} if data is MISSING else data
        terms = [t for t in data.get('terms', []) if isinstance(t, str)] if isinstance(data.get('terms'), list) else []
        replacements = ({k: v for k, v in data['replacements'].items() if isinstance(v, str)}
                        if isinstance(data.get('replacements'), dict) else {})
        found.append((terms, replacements))
    return found[0], found[1], warnings


def merged_vocabulary():
    """合併方式與引擎相同：個人詞在前，並取代內建裡寫法相同的詞；替換規則個人優先。"""
    (shipped_terms, shipped_repl), (personal_terms, personal_repl), warnings = load_vocabulary_files()
    profile = _personal_module().load_profile(data_dir())
    warnings += profile['warnings']
    preferred = {vocabulary_key(t) for t in personal_terms}
    terms = [{'term': t, 'source': 'personal'} for t in dict.fromkeys(personal_terms)]
    shipped_keys = {vocabulary_key(t) for t in shipped_terms}
    listed = {t['term'] for t in terms}
    profile_terms = [t for t in profile['builtin_rank_terms'] if vocabulary_key(t) not in shipped_keys]
    for source, group in (('shipped', shipped_terms), ('profile', profile_terms)):
        for t in dict.fromkeys(group):
            if vocabulary_key(t) not in preferred and t not in listed:
                listed.add(t)
                terms.append({'term': t, 'source': source})
    merged = {**shipped_repl, **personal_repl}
    replacements = [{'from': k, 'to': v, 'source': 'personal' if k in personal_repl else 'shipped'}
                    for k, v in merged.items()]
    return terms, replacements, warnings


# ---------------------------------------------------------------- 參數整理

def int_arg(args, name, default, low, high):
    value = args.get(name)
    if value is None:
        return default
    if isinstance(value, str) and re.fullmatch(r'\s*-?\d+\s*', value):
        value = int(value)
    elif isinstance(value, float) and value.is_integer():
        value = int(value)
    if isinstance(value, bool) or not isinstance(value, int):
        raise ToolError('%s 必須是整數（%d 到 %d）' % (name, low, high))
    return max(low, min(high, value))


def bool_arg(args, name, default):
    value = args.get(name)
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, str) and value.strip().lower() in ('true', 'false'):
        return value.strip().lower() == 'true'
    raise ToolError('%s 必須是 true 或 false' % name)


# ---------------------------------------------------------------- 工具

TOOLS = {}
NO_ARGUMENTS = {'type': 'object', 'properties': {}, 'additionalProperties': False}


def tool(name, description, schema=NO_ARGUMENTS):
    def register(function):
        TOOLS[name] = {
            'definition': {
                'name': name,
                'description': description,
                'inputSchema': schema,
                'annotations': {'readOnlyHint': True, 'destructiveHint': False,
                                'idempotentHint': True, 'openWorldHint': False},
            },
            'handler': function,
        }
        return function
    return register


@tool('ownvoice_recent_dictations',
      '列出使用者最近的語音口述結果（整理後的文字），新的在前。唯讀；沒有文字的失敗錄音會略過。'
      '時間是台北時間（ISO 8601）。需要看辨識原文（未整理）時才把 include_raw 設為 true。' + PRIVACY_NOTE,
      {'type': 'object', 'additionalProperties': False, 'properties': {
          'limit': {'type': 'integer', 'minimum': 1, 'maximum': RECENT_MAX, 'default': RECENT_DEFAULT,
                    'description': '要回幾筆，預設 %d，最多 %d' % (RECENT_DEFAULT, RECENT_MAX)},
          'include_raw': {'type': 'boolean', 'default': False,
                          'description': '是否一併附上辨識原文（raw）。預設不附'}}})
def recent_dictations(args):
    limit = int_arg(args, 'limit', RECENT_DEFAULT, 1, RECENT_MAX)
    include_raw = bool_arg(args, 'include_raw', False)
    history = load_history()
    if history is None:
        return unavailable('還沒有口述紀錄（找不到 history.json）。')
    usable = newest_first([e for e in history if text_of(e, 'polished').strip()])
    return {'available': True, 'timezone': TIMEZONE_LABEL, 'returned': min(limit, len(usable)),
            'total_usable': len(usable), 'dictations': [present(e, include_raw) for e in usable[:limit]]}


@tool('ownvoice_vocabulary',
      '回傳原聲的字庫：辨識時優先採用的詞（terms），以及固定替換規則（replacements）。'
      '每一項標示來源：personal 是使用者個人的 vocabulary.local.json，shipped 是內建的 vocabulary.json，'
      'profile 是個人設定 personal-profile.json 裡排在內建位置的名稱。唯讀。')
def vocabulary(args):
    terms, replacements, warnings = merged_vocabulary()
    result = {'available': True, 'terms': terms, 'replacements': replacements,
              'counts': {'terms': len(terms), 'personal_terms': sum(t['source'] == 'personal' for t in terms),
                         'replacements': len(replacements),
                         'personal_replacements': sum(r['source'] == 'personal' for r in replacements)},
              'note': '兩邊都有的詞算 personal。replacements 是「辨識出 from 就寫成 to」。'}
    if warnings:
        result['warnings'] = warnings
    return result


@tool('ownvoice_style_profile',
      '回傳使用者匯出的語氣包 style-profile.json（原樣）：明確保存的修正範例、專名修正、'
      '自動學到的詞摘要與來源指標。尚未匯出時回 available=false 與說明。唯讀。' + PRIVACY_NOTE)
def style_profile(args):
    data = read_json(data_dir() / 'style-profile.json')
    if data is MISSING:
        return unavailable('尚未匯出語氣包（找不到 style-profile.json）。')
    return data


@tool('ownvoice_learning_status',
      '回報原聲從使用者改字的動作裡自動學到哪些詞：已生效的詞（改前→改後，辨識後會自動替換），'
      '以及還在等確認的候選數量。唯讀；不回傳候選內容，也不回傳整段原始口述'
      '（只在特定前後文才替換的詞，會附上前後各最多十幾個字的前後文）。')
def learning_status(args):
    path = data_dir() / 'automatic-edits.json'
    if not path.is_file():
        return unavailable('還沒有自動學到的詞（找不到 automatic-edits.json）。')
    if str(ENGINE_DIR) not in sys.path:
        sys.path.insert(0, str(ENGINE_DIR))
    try:
        from automatic_edits import AutomaticEdits
    except Exception as error:
        raise ToolError('無法載入引擎的「自動學詞」判斷（%s）。這個工具暫時不能用，其他工具不受影響。'
                        % type(error).__name__) from None
    known_terms = [item['term'] for item in merged_vocabulary()[0]]
    status = AutomaticEdits(data_dir(), known_terms).status()
    if not status.get('available'):
        return unavailable(status.get('warning') or '自動用詞記憶無法讀取。')
    active = []
    for term in status['active_terms']:
        item = {'before': term['before'], 'after': term['after'], 'kind': term.get('kind'),
                'activation_reason': term.get('activation_reason'), 'origin_count': term.get('origin_count')}
        if term.get('kind') == 'contextual_wording':
            item['context'] = {key: term[key] for key in ('left_context', 'right_context', 'sentence_start', 'sentence_end')
                               if term.get(key) is not None}
        active.append(item)
    return {'available': True, 'active_count': status['active_count'],
            'candidate_count': status['candidate_count'], 'conflict_count': status.get('conflict_count', 0),
            'observation_count': len(status['observations']), 'active_terms': active,
            'note': 'active 是已生效、辨識後會自動替換的詞。candidate 還沒生效，要再有一次獨立口述出現同樣修正，'
                    '或使用者在原聲裡明確接受，才會生效。kind：known_dictionary 是改成字庫裡的詞，'
                    'near_spelling_name 是拼字相近的專名，chinese_name_candidate 是中文名稱，'
                    'contextual_wording 只在 context 描述的前後文相符時才替換；observed_name（英文名稱）與 '
                    'observed_homophone（同音字詞）改一次就先暫定生效（activation_reason 為 provisional_one_edit），'
                    '再有一次獨立口述同樣修正就轉正，之後出現矛盾的修改會自動停用。'}


@tool('ownvoice_search',
      '在口述紀錄的整理後文字與辨識原文裡，做不分大小寫的關鍵字搜尋，新的在前，最多回 %d 筆。'
      '只有原文命中時，才會附上 raw。唯讀。' % SEARCH_MAX + PRIVACY_NOTE,
      {'type': 'object', 'additionalProperties': False, 'required': ['query'], 'properties': {
          'query': {'type': 'string', 'minLength': 1, 'description': '要找的字或詞（子字串比對）'}}})
def search(args):
    query = args.get('query')
    if not isinstance(query, str) or not query.strip():
        raise ToolError('query 必須是非空白的字串')
    needle = query.strip().casefold()
    history = load_history()
    if history is None:
        return unavailable('還沒有口述紀錄（找不到 history.json）。')
    hits = []
    for entry in newest_first(history):
        places = [name for name in ('polished', 'raw') if needle in text_of(entry, name).casefold()]
        if places:
            hits.append((entry, places))
    matches = []
    for entry, places in hits[:SEARCH_MAX]:
        item = present(entry, include_raw='raw' in places)
        item['matched_in'] = places
        matches.append(item)
    return {'available': True, 'timezone': TIMEZONE_LABEL, 'query': query.strip(),
            'returned': len(matches), 'total_matches': len(hits), 'matches': matches}


# ---------------------------------------------------------------- JSON-RPC / MCP

def rpc_initialize(params):
    version = params.get('protocolVersion')
    return {'protocolVersion': version if isinstance(version, str) and version else DEFAULT_PROTOCOL,
            'capabilities': {'tools': {}},
            'serverInfo': {'name': SERVER_NAME, 'version': SERVER_VERSION}}


def rpc_ping(params):
    return {}


def rpc_tools_list(params):
    return {'tools': [entry['definition'] for entry in TOOLS.values()]}


def tool_result(payload, is_error=False):
    result = {'content': [{'type': 'text', 'text': json.dumps(payload, ensure_ascii=False, separators=(',', ':'))}]}
    if is_error:
        result['isError'] = True
    return result


def rpc_tools_call(params):
    name = params.get('name')
    entry = TOOLS.get(name) if isinstance(name, str) else None
    if entry is None:
        raise RpcError(-32602, 'Unknown tool: %s' % (name,))
    arguments = params.get('arguments')
    if arguments is None:
        arguments = {}
    if not isinstance(arguments, dict):
        raise RpcError(-32602, 'arguments must be an object')
    try:
        return tool_result(entry['handler'](arguments))
    except ToolError as error:
        return tool_result({'error': str(error)}, is_error=True)
    except Exception:
        traceback.print_exc(file=sys.stderr)
        return tool_result({'error': '工具發生預料之外的錯誤，詳情在伺服器的 stderr。'}, is_error=True)


METHODS = {'initialize': rpc_initialize, 'ping': rpc_ping,
           'tools/list': rpc_tools_list, 'tools/call': rpc_tools_call}


def error_reply(request_id, code, message):
    return {'jsonrpc': '2.0', 'id': request_id, 'error': {'code': code, 'message': message}}


def handle(message):
    """處理一則訊息。通知（沒有 id）不回覆，回 None。"""
    if not isinstance(message, dict):
        return error_reply(None, -32600, 'Invalid Request')
    method = message.get('method')
    if not isinstance(method, str):
        # 沒有 method 的訊息：客戶端對我們回覆的回覆就略過，其他才算格式錯誤。
        if 'id' in message and ('result' in message or 'error' in message):
            return None
        return error_reply(message.get('id'), -32600, 'Invalid Request')
    if 'id' not in message:
        return None
    request_id = message['id']
    function = METHODS.get(method)
    if function is None:
        return error_reply(request_id, -32601, 'Method not found: %s' % method)
    params = message.get('params')
    if params is None:
        params = {}
    if not isinstance(params, dict):
        return error_reply(request_id, -32602, 'params must be an object')
    try:
        return {'jsonrpc': '2.0', 'id': request_id, 'result': function(params)}
    except RpcError as error:
        return error_reply(request_id, error.code, error.message)
    except Exception:
        traceback.print_exc(file=sys.stderr)
        return error_reply(request_id, -32603, 'Internal error')


def process(payload):
    try:
        message = json.loads(payload.decode('utf-8'))
    except (UnicodeDecodeError, ValueError, RecursionError):
        return error_reply(None, -32700, 'Parse error')
    if isinstance(message, list):
        if not message:
            return error_reply(None, -32600, 'Invalid Request')
        replies = [reply for reply in map(handle, message) if reply is not None]
        return replies or None
    return handle(message)


# ---------------------------------------------------------------- stdio 收發

def read_frame(stream):
    """讀一則訊息，回傳 (原始位元組, 格式)。格式是 'line'（一行一則）或 'length'（Content-Length）。
    輸入結束回 (None, None)。"""
    while True:
        line = stream.readline()
        if not line:
            return None, None
        line = line.strip()
        if not line:
            continue
        if not line.lower().startswith(b'content-length:'):
            return line, 'line'
        length = None
        header = line
        while header:
            name, _, value = header.partition(b':')
            if name.strip().lower() == b'content-length':
                try:
                    length = int(value.strip())
                except ValueError:
                    length = None
            header = stream.readline()
            if not header:
                return None, None
            header = header.strip()
        if length is None or not 0 <= length <= MAX_FRAME_BYTES:
            return b'', 'length'     # 會被當成無法解析的訊息，回 -32700
        body = stream.read(length)
        if len(body) < length:
            return None, None
        return body, 'length'


def encode(message):
    text = json.dumps(message, ensure_ascii=False, separators=(',', ':'))
    try:
        text.encode('utf-8')
    except UnicodeEncodeError:        # 內容裡有不成對的代理字元：改用 \u 跳脫，仍是合法 JSON
        text = json.dumps(message, ensure_ascii=True, separators=(',', ':'))
    for char in LINE_SEPARATORS:
        text = text.replace(char, '\\u%04x' % ord(char))
    return text.encode('utf-8')


def write_frame(stream, message, framing):
    body = encode(message)
    if framing == 'length':
        stream.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
    else:
        stream.write(body + b'\n')
    stream.flush()


def main():
    stdin, stdout = sys.stdin.buffer, sys.stdout.buffer
    sys.stdout = sys.stderr          # 協定只走 stdout 的原始通道；其他程式碼誤印的東西改去 stderr
    try:
        while True:
            payload, framing = read_frame(stdin)
            if payload is None:
                return 0
            reply = process(payload)
            if reply is not None:
                write_frame(stdout, reply, framing)
    except (BrokenPipeError, KeyboardInterrupt):
        return 0


if __name__ == '__main__':
    sys.exit(main())
