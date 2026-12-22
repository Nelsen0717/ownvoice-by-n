"""Merge shipped names with personal additions; normalize only known spellings.

User edits remain the authority for novel names. Frequency of a recognizer's
output alone never promotes a guessed spelling to the vocabulary.
"""
import json
import re
from personal import legacy_vocabulary_path, load_profile, migrate_legacy_vocabulary, read_vocabulary_path, vocabulary_path
from spoken_cleanup import map_unprotected, protected_spans


def _literal_name_context(text, start, end):
    """Recognize naming the token, not an unrelated 'change the button' task."""
    left = re.split(r'[，,。！？!?；;\n]', text[:start])[-1]
    right = re.split(r'[，,。！？!?；;\n]', text[end:])[0]
    if re.search(r'故意|拼字|拼寫|取名|命名|字面|原文|叫做|叫作', left):
        return True
    # A pause or a colon immediately after "write/change to" is still a
    # literal instruction. Do not extend this through intervening words.
    full_left = text[:start]
    return bool(re.search(r'(?:寫成|改成)[\s，,：:]*$', full_left) or
                re.match(r'\s*(?:改成|寫成|拼成|取名為|命名為|這個(?:字|詞|名稱)|(?:是)?故意.*(?:拼|寫)|(?:的)?(?:拼字|拼寫|字面))', right))


def load_vocabulary(root, data_dir):
    """內建字庫在 root/config；自己加的名稱與個人設定在資料目錄（personal.py）。

    順序：自己加的名稱 → 內建 → 個人設定裡「排在內建位置」的名稱。
    """
    base = json.loads((root / 'config/vocabulary.json').read_text())
    personal = _read_personal(root, data_dir)
    profile = load_profile(data_dir)
    key = lambda t: re.sub(r'\s', '', t).casefold() if t.isascii() else t
    preferred = {key(t) for t in personal.get('terms', [])}
    base_keys = {key(t) for t in base['terms']}
    ranked = base['terms'] + [t for t in profile['builtin_rank_terms'] if key(t) not in base_keys]
    return {'terms': list(dict.fromkeys(personal.get('terms', []) + [t for t in ranked if key(t) not in preferred])),
            'personal': list(personal.get('terms', [])),
            'replacements': {**base.get('replacements', {}), **personal.get('replacements', {})},
            'name_candidates': {row['heard']: row['name'] for row in profile['name_candidates']},
            'name_descriptions': [dict(row) for row in profile['name_candidates']]}


# ---- Whisper 的開場提示：先放從他改字學到的寫法，再放自己加的名稱，最後是內建字庫 ----
# 學到的寫法排第一：那正是辨識器已經聽錯過的詞。提示只有約 223 個 token，
# 放不下的名稱整個略過，不會切成半個字。
ASR_PROMPT_LEAD = '以下是台灣繁體中文口述，可能夾雜英文名稱。'
# mlx_whisper keeps only the LAST n_text_ctx // 2 - 1 = 223 prompt tokens and
# silently drops the front. Stay inside that budget so no name is cut off.
WHISPER_PROMPT_TOKENS = 223


def estimate_tokens(text):
    """Conservative stand-in for the Whisper tokenizer (CJK ≈ 1.5 bytes per token)."""
    return (len((' ' + text.strip()).encode('utf-8')) + 1) // 2 + 1


GROUP_TOKENS = (80, 80)   # learned spellings, then the user's own names; built-ins get the rest


def asr_prompt(*groups, count_tokens=None, budget=WHISPER_PROMPT_TOKENS, quotas=GROUP_TOKENS):
    """Name groups in priority order; duplicates (any case/spacing) appear once.

    Each group may spend its own share of the token budget (learned 80, the
    user's own names 80, built-ins the rest); whatever a group leaves unused
    passes to the next one. The whole prompt never exceeds the budget.
    """
    count = count_tokens or estimate_tokens
    chosen, seen, carry = [], set(), 0
    used = count(ASR_PROMPT_LEAD + '')
    for index, group in enumerate(groups):
        share = quotas[index] if index < len(quotas) else None
        allowance = None if share is None else share + carry
        spent = 0
        for term in group:
            if not isinstance(term, str) or not term.strip() or len(term) > 40:
                continue
            key = _term_key(term)
            if key in seen:
                continue
            total = count(ASR_PROMPT_LEAD + '、'.join(chosen + [term]))
            cost = total - used
            if total > budget or (allowance is not None and spent + cost > allowance):
                continue
            seen.add(key)
            chosen.append(term)
            used, spent = total, spent + cost
        carry = 0 if allowance is None else allowance - spent
    return ASR_PROMPT_LEAD + '、'.join(chosen)


def normalize_names(text, terms, blocked=()):
    """Case/spacing only, no fuzzy matching Cloud/Growth to a product name."""
    blocked_keys = {re.sub(r'\s', '', t).casefold() for t in blocked}
    names = sorted((t for t in terms if t.isascii() and re.fullmatch(r'[A-Za-z][A-Za-z0-9]*(?: [A-Za-z0-9]+)*', t)), key=len, reverse=True)
    if not names:
        return text, []
    patterns = ['[ \\t]*'.join(map(re.escape, name.split())) for name in names]
    pattern = re.compile(r'(?<![A-Za-z0-9_./@-])(?:' + '|'.join('(?P<n%d>%s)' % (i,p) for i,p in enumerate(patterns)) + r')(?![A-Za-z0-9_./@-])', re.I)
    edits = []
    def segment(value):
        def replace(match):
            target = names[int(match.lastgroup[1:])]
            if _literal_name_context(match.string, match.start(), match.end()):
                return match[0]
            if re.sub(r'\s', '', target).casefold() in blocked_keys or re.sub(r'\s', '', match[0]).casefold() in blocked_keys:
                return match[0]
            if match[0] != target:
                edits.append({'before': match[0], 'after': target, 'kind': 'known_name_format'})
            return target
        pieces = re.split(r"((?<![A-Za-z0-9])'[^'\n]*(?:'|$))", value)
        for i in range(0, len(pieces), 2):
            pieces[i] = pattern.sub(replace, pieces[i])
        return ''.join(pieces)
    return map_unprotected(text, segment), edits

# 辨識器把某個名稱聽成的近音拼法（heard → name）。只當建議、要模型確認才換，
# 從不直接替換。內建沒有任何一組：每位使用者在個人設定（personal-profile.json）裡自己的。
NAME_CHECK_LEAD = '你只判斷語音辨識的軟體名稱錯字。'
NAME_CHECK_RULES = ('辨識詞是候選名稱的近音拼法；每一處上下文都在討論或使用這項軟體時答是。'
                    '若在故意命名、拼字、比較不同名稱、字面引用，或不是軟體名稱，答否。不確定答否。只答是或否，不重寫。')


def name_check_prompt(rows):
    """名稱判斷的系統提示：只列這位使用者個人設定裡的名稱與說明。"""
    names, seen = [], set()
    for row in rows:
        name = row.get('name', '')
        if not name or name in seen:
            continue
        seen.add(name)
        description = row.get('description') or ''
        names.append(f'{name}（{description}）' if description else name)
    if not names:
        return NAME_CHECK_LEAD + NAME_CHECK_RULES
    listed = names[0] if len(names) == 1 else '、'.join(names[:-1]) + '與 ' + names[-1]
    return NAME_CHECK_LEAD + f'使用者常用 {listed}。' + NAME_CHECK_RULES


def name_occurrences(text, before, after):
    """Eligible occurrences only; quoted or compared names keep their spelling.

    Unrelated sentences may contain a quote, URL, negation or the correct name.
    Those must not disable correction of every other occurrence in a long take.
    """
    protected = protected_spans(text)
    matches = []
    for match in re.finditer(r'(?<![A-Za-z0-9_./@-])' + re.escape(before) + r'(?![A-Za-z0-9_./@-])', text):
        if any(a < match.end() and match.start() < b for a, b in protected):
            continue
        if _literal_name_context(text, match.start(), match.end()):
            continue
        left = re.split(r'[。！？!?\n]', text[:match.start()])[-1]
        right = re.split(r'[。！？!?\n]', text[match.end():])[0]
        sentence = left + match[0] + right
        if (after.casefold() in sentence.casefold() or
                re.search(r'不是|不同|區別|不等於|而非', sentence)):
            continue
        matches.append(match)
    return matches


def name_candidates(text, terms, source, candidates=None):
    if source not in {'microphone', 'imported'}:
        return {}
    return {before: after for before,after in (candidates or {}).items()
            if after in terms and name_occurrences(text, before, after)}



def accept_name_decision(original, decision, before, after, candidates=None):
    if decision.strip() != '是' or name_candidates(original, [after], 'microphone', candidates).get(before) != after:
        return original, []
    matches = name_occurrences(original, before, after)
    revised = original
    for match in reversed(matches):
        revised = revised[:match.start()] + after + revised[match.end():]
    return revised, [{'before':before,'after':after,'count':len(matches),'kind':'contextual_name'}]


# ---- 個人字庫：使用者自己加的名稱，存在資料目錄的 vocabulary.local.json（personal.py） ----

def _term_key(term):
    return re.sub(r'\s', '', term).casefold() if term.isascii() else re.sub(r'\s+', ' ', term.strip())


def split_terms(text):
    """把貼上的一段文字切成名稱：逗號、頓號、分號、換行分開；同一個詞只留一次。"""
    out, seen = [], set()
    for piece in re.split(r'[,，、;；\n\r\t]+', text or ''):
        term = re.sub(r'\s+', ' ', piece.strip())
        if not term or len(term) > 40:
            continue
        key = _term_key(term)
        if key in seen:
            continue
        seen.add(key)
        out.append(term)
    return out


def personal_path(root, data_dir):
    """目前該讀的個人字庫檔（資料目錄；還沒搬過來時是專案裡的舊位置）。"""
    return read_vocabulary_path(legacy_vocabulary_path(root), data_dir)


def _read_personal(root, data_dir):
    path = personal_path(root, data_dir)
    return json.loads(path.read_text()) if path.is_file() else {}


def _write_personal(root, data_dir, personal):
    # 寫之前先把舊位置的字庫複製過來（不碰舊位置），寫入一律只進資料目錄。
    migrate_legacy_vocabulary(legacy_vocabulary_path(root), data_dir, link=False)
    path = vocabulary_path(data_dir)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    tmp = path.with_suffix('.json.tmp')
    tmp.write_text(json.dumps(personal, ensure_ascii=False, indent=2) + '\n')
    tmp.chmod(0o600)
    tmp.replace(path)


def personal_terms(root, data_dir):
    return list(_read_personal(root, data_dir).get('terms', []))


def add_personal_terms(root, data_dir, terms):
    """加進個人字庫。已有同拼法的略過；同一名稱換了寫法就以新寫法為準。"""
    personal = _read_personal(root, data_dir)
    current = list(personal.get('terms', []))
    base_terms = json.loads((root / 'config/vocabulary.json').read_text())['terms'] + load_profile(data_dir)['builtin_rank_terms']
    known = {_term_key(t): t for t in base_terms}
    known.update({_term_key(t): t for t in current})
    added, skipped = [], []
    for term in terms:
        key = _term_key(term)
        if known.get(key) == term:
            skipped.append(term)
            continue
        current = [t for t in current if _term_key(t) != key]
        known[key] = term
        current.append(term)
        added.append(term)
    if added:
        personal['terms'] = current
        _write_personal(root, data_dir, personal)
    return {'added': added, 'skipped': skipped, 'personal': current, 'vocabulary': load_vocabulary(root, data_dir)}


def remove_personal_term(root, data_dir, term):
    """只移除自己加的名稱；內建字庫不動。"""
    personal = _read_personal(root, data_dir)
    current = list(personal.get('terms', []))
    key = _term_key(term)
    remaining = [t for t in current if _term_key(t) != key]
    removed = len(remaining) != len(current)
    if removed:
        personal['terms'] = remaining
        _write_personal(root, data_dir, personal)
    return {'removed': removed, 'personal': remaining, 'vocabulary': load_vocabulary(root, data_dir)}
