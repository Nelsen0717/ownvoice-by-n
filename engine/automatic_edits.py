"""Scoped vocabulary observations, separate from explicitly saved style examples.

The caller observes only the just-dictated span. This module cannot authenticate
keyboard intent: source labels are provenance, never proof of human authorship.
"""
from contextlib import contextmanager
from datetime import datetime, timezone
import difflib
import fcntl
from functools import lru_cache
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import uuid
import copy
import unicodedata
from common_words import COMMON_ENGLISH_WORDS, dictionary_word
from spoken_cleanup import protected_spans as _protected_spans

MAX_OBSERVATIONS = 100
MAX_TEXT = 4000
MAX_BYTES = 4 * 1024 * 1024
HAN = r'[\u4e00-\u9fff]'
LATIN = r'[A-Za-z]'
UNSAFE_CHARS = set('不沒無非否未勿別零〇一二三四五六七八九十百千萬億兩')
# Single characters have too little meaning on their own to be global terms.
# These changes remain in observations but cannot become automatic preferences.
SINGLE_HAN_UNSAFE = UNSAFE_CHARS | set(
    '我你妳他她它牠您誰咱俺其此彼這那'
    '元塊圓角分錢萬億秒時日天週月年歲公斤克噸米尺寸升毫趴成倍個位次件張台臺隻支條本'
    '好壞優劣喜愛恨厭樂怒悲愁哭笑痛苦悔'
    '大小多少高低長短快慢增減升降早晚先後上下左右前內外南北東西正反對錯真假是能可要需應必會肯敢得准'
    '贊讚褒貶拒允禁停撤')
SENTENCE_BREAK = r'[。！？.!?\n]'
COMMON_PROSE = set(('難過 開心 高興 快樂 漂亮 醜陋 美好 幸福 痛苦 喜歡 討厭 支持 反對 同意 拒絕 '
    '完成 確認 研究 重要 今天 明天 昨天 現在 之後 之前 大家 我們 他們 你們 內容 事情 問題 '
    '謝謝 很好 非常 可以 應該 必須 需要 希望 王者 張開 展開 收到 謝絕 方形 方向 周圍 林木 江湖 黃色').split())
COMMON_ENGLISH = set(('no not never none yes good bad happy sad love hate can cannot will wont must '
    'maybe always all some many more less true false right wrong ready busy first last today tomorrow '
    'yesterday very nice fine well better best new old keep send stop done great beautiful ugly').split())
NAME_LEFT = ('使用', '用', '開啟', '啟動', '打開', '透過', '切換到', '專案', '品牌', '公司', '叫做', '名為',
             '客戶', '同事', '聯絡', '找', '請', '拜託', '介紹', '名字是')
NAME_RIGHT = ('先生', '小姐', '老師', '同學', '公司', '科技', '團隊', '幫', '協助', '整理', '處理',
              '開會', '今天', '明天', '的', '說', '來', '去', '做', '，', '。', '！', '？', ',', '.', '!', '?')
SURNAMES = set('陳林黃張李王吳劉蔡楊許鄭謝洪郭邱曾廖賴徐周葉蘇莊呂江何蕭羅高潘簡朱鍾彭游詹胡施沈余盧梁趙顏柯孫魏戴范方宋鄧杜侯曹薛丁卓阮馬董石姚')

# ---- One paste, several small corrections; some are safe to remember at once ----
# A pasted passage is aligned per token (one Han character, one Latin/number
# word, whitespace, one punctuation mark). Each short replacement is judged on
# its own with every other correction already applied around it.
TOKEN = re.compile(r'[A-Za-z0-9]+|\s+|.', re.S)
MAX_HUNK_HAN = 8
MAX_HUNK_WORDS = 4
MAX_HUNKS = 12
MAX_ALIGN_TOKENS = 6000
# Kinds learned from one observed edit (marked provisional until repeated).
OBSERVED_KINDS = ('observed_name', 'observed_homophone')
# Characters typically used to write a foreign name by sound (克勞德 → Claude).
# A Han span made only of these may be corrected to its Latin original at once;
# ordinary words (普通 → Claude) may not.
TRANSLITERATION = set('阿埃艾愛安昂奧澳巴拜班邦包保鮑貝本比畢彼賓波玻伯博布柏卜查達戴丹黛道德得迪蒂帝丁杜敦頓多鐸俄厄恩爾法凡梵菲斐芬'
                      '芙佛弗福夫富伏蓋甘岡高戈哥格葛古谷瓜圭哈海罕漢赫亨洪胡華惠霍基吉加嘉賈傑捷金津卡凱坎康考柯科克肯庫寇昆拉萊蘭朗勞'
                      '樂雷蕾黎李利里麗莉莉連林琳琉盧魯路倫羅洛馬瑪麥曼梅美蒙孟米密敏摩莫姆穆納娜奈南內尼妮紐諾歐帕派潘佩珀皮普奇琪'
                      '齊喬切丘酋瑞若撒薩塞桑瑟沙莎森史斯絲索蘇塔泰坦湯唐特提托圖瓦威韋維溫沃烏西希席錫夏謝辛休修雅亞楊耶伊易英尤猶'
                      '約扎詹哲珍茲澤姿祖遜佐')
FUNCTION_CHARS = set('的了是在和與跟及或把被將就也都還很再又才只而且並從向對給讓使由為以於之其這那個們地得著過嗎呢吧啊呀喔哦嗯欸')
PRONOUNS = set('我你妳他她它牠您誰咱俺')
NAME_TOKEN = r"[A-Za-z0-9][A-Za-z0-9.+#&'-]*"
NAME_PHRASE = re.compile(NAME_TOKEN + r'(?: ' + NAME_TOKEN + r'){0,3}')
# A Latin word glued to these is part of an address, path, file or handle
# (cavna@x.com, ~/cavna/x, cavna.js, a.cavna); never rewrite it there.
LINK_CHARS = set('@/\\._-~:#')


def session_id(value):
    if not isinstance(value, str):
        raise ValueError('session_id／origin_id 必須是 UUID')
    try:
        parsed = uuid.UUID(value)
    except ValueError:
        raise ValueError('session_id／origin_id 必須是 UUID') from None
    if str(parsed).lower() != value.lower():
        raise ValueError('UUID 請使用完整含連字號的格式')
    return str(parsed).upper()


def word_pattern(word):
    pattern = re.escape(word)
    if word.isascii():
        pattern = r'(?<![A-Za-z0-9_])' + pattern + r'(?![A-Za-z0-9_])'
    return pattern


def _key(word):
    return word.casefold() if word.isascii() else word


def _common_english(word):
    return word.casefold() in COMMON_ENGLISH or word.casefold() in COMMON_ENGLISH_WORDS


@lru_cache(maxsize=1)
def _lexicon():
    """Known Chinese words from the bundled OpenCC phrase tables, if present.

    Partial by design: only used to say "this is already a real word", never
    to invent a correction. Missing tables simply mean a smaller lexicon.
    """
    words = set(COMMON_PROSE)
    try:
        spec = importlib.util.find_spec('opencc')
        folder = Path(spec.origin).parent/'dictionary' if spec and spec.origin else None
    except (ImportError, ValueError):
        folder = None
    for name in ('STPhrases.txt', 'TWPhrases.txt', 'TSPhrases.txt'):
        try:
            with open(folder/name, encoding='utf-8') as handle:
                for line in handle:
                    for word in line.split():
                        if 2 <= len(word) <= 6 and re.fullmatch(HAN+'+', word):
                            words.add(word)
        except (OSError, TypeError):
            continue
    return frozenset(words)


def _protected_at(text, start, end):
    return any(a < end and start < b for a, b in _protected_spans(text))


def _scope_key(term):
    return (_key(term['before']), term.get('left_context'), term.get('right_context'),
            term.get('sentence_start', False), term.get('sentence_end', False))


def _fingerprint(term):
    return {key: term[key] for key in ('before', 'after', 'left_context', 'right_context',
                                      'sentence_start', 'sentence_end') if key in term}


def derive_contextual_term(before, after):
    """Remember one short Han correction only inside its unchanged surroundings.

    This is a local wording preference, not a new name or a global spelling rule.
    Fixed context never shrinks after repeated observations or explicit acceptance.
    """
    first = 0
    while first < min(len(before), len(after)) and before[first] == after[first]:
        first += 1
    suffix = 0
    while suffix < min(len(before), len(after))-first and before[-1-suffix] == after[-1-suffix]:
        suffix += 1
    old_end, new_end = len(before)-suffix, len(after)-suffix
    old, new = before[first:old_end], after[first:new_end]
    single = len(old) == len(new) == 1
    if not (1 <= len(old) == len(new) <= 4 and old != new and
            re.fullmatch(HAN+'+', old) and re.fullmatch(HAN+'+', new)):
        return None
    if (set(old+new) & SINGLE_HAN_UNSAFE if single else not _safe_word_pair(old, new)):
        return None
    # A changed named entity can be a change of intention. It must continue
    # through the existing name/corroboration rules, not this fallback.
    if _name_context(after, first, new_end, chinese=True):
        return None
    if _protected_at(before, first, old_end) or _protected_at(after, first, new_end):
        return None
    if single:
        full_left = re.split(SENTENCE_BREAK, after[:first])[-1]
        full_right = re.split(SENTENCE_BREAK, after[new_end:])[0]
        left, right = full_left[-12:], full_right[:12]
        edges = {'sentence_start':len(full_left) <= 12, 'sentence_end':len(full_right) <= 12}
        counts = [len(re.findall(HAN+'|[A-Za-z]', side)) for side in (left, right)]
        # Short fragments need an actual sentence edge, not merely a shorter
        # suffix that could match inside an unrelated compound in the next use.
        if sum(counts) < 7 or any(count < (1 if edge else 4)
                for count, edge in zip(counts, edges.values())):
            return None
        return {'before':old, 'after':new, 'kind':'contextual_wording',
                'left_context':left, 'right_context':right, **edges,
                'requires_corroboration':True}
    left, right = after[max(0, first-12):first], after[new_end:new_end+12]
    left = re.split(r'[。！？.!?\n]', left)[-1]
    right = re.split(r'[。！？.!?\n]', right)[0]
    if any(len(re.findall(HAN+'|[A-Za-z]', side)) < 4 for side in (left, right)):
        return None
    term = {'before':old, 'after':new, 'kind':'contextual_wording',
            'left_context':left, 'right_context':right}
    # Only a misheard word (sounds alike, and the old form is not a real
    # word) is clear from one edit. 客戶→廠商, 增加→減少, 時間→實踐 wait.
    if not _misheard_word(old, new):
        term['requires_corroboration'] = True
    return term


def _known_word(word):
    from readings import is_word
    return word in _lexicon() or is_word(word) is True


def _misheard_word(old, new):
    from readings import sounds_alike
    return sounds_alike(old, new) is True and not _known_word(old)


def _safe_word_pair(old, new):
    if not (2 <= len(old) <= 24 and 2 <= len(new) <= 24) or old == new:
        return False
    if not all(re.fullmatch(r'[A-Za-z]+|[\u4e00-\u9fff]+', word) for word in (old, new)):
        return False
    if set(old + new) & UNSAFE_CHARS:
        return False
    return not any(word.casefold() in COMMON_ENGLISH or any(prose in word for prose in COMMON_PROSE) for word in (old, new))


def _fit(before, after, start, end):
    """A whole replacement must explain every change outside boundary spaces."""
    left, right = after[:start].rstrip(), after[end:].lstrip()
    if not before.startswith(left) or (right and not before.endswith(right)):
        return None
    stop = len(before)-len(right) if right else len(before)
    if stop < len(left):
        return None
    raw_old = before[len(left):stop]
    old, new = raw_old.strip(), after[start:end]
    if not _safe_word_pair(old, new):
        return None
    if _protected_at(before, len(left), stop) or _protected_at(after, start, end):
        return None
    # An ASCII token cannot be carved out of a larger identifier.
    if old.isascii():
        old_start = len(left) + len(raw_old) - len(raw_old.lstrip())
        old_end = stop - len(raw_old) + len(raw_old.rstrip())
        if re.search(r'[A-Za-z0-9_]', before[old_start-1:old_start]) or re.search(r'[A-Za-z0-9_]', before[old_end:old_end+1]):
            return None
    return old, new


def _name_context(after, start, end, chinese=False):
    left, right = after[:start].rstrip(), after[end:].lstrip()
    left_cue = left.endswith(NAME_LEFT) or bool(re.search(r'\b(?:use|open|project|brand|called|contact|ask)$', left, re.IGNORECASE))
    right_cue = not right or right.startswith(NAME_RIGHT)
    if not chinese:
        return (not left and not right) or left_cue
    word = after[start:end]
    if any(marker in word for marker in ('先生','小姐','老師','同學','幫','協助','整理','處理','開會','今天','明天','的','說','來','去','做')):
        return False
    at_sentence_start = not left or left[-1:] in '。！？.!?\n'
    return right_cue and (left_cue or at_sentence_start and word[0] in SURNAMES and len(word) <= 3)


def derive_term(before, after, known_terms):
    """Return at most one lexical correction; prose changes yield no rule."""
    if not after.strip() or before == after:
        return None
    candidates = []
    known_terms = {term for term in known_terms if isinstance(term, str)}
    for term in sorted(known_terms, key=lambda value: (-len(value), value)):
        if not isinstance(term, str) or not 2 <= len(term) <= 24:
            continue
        for match in re.finditer(word_pattern(term), after):
            pair = _fit(before, after, *match.span())
            has_context = bool(after[:match.start()].strip() or after[match.end():].strip())
            named_context = has_context and _name_context(after, *match.span(), chinese=not term.isascii())
            if pair and named_context and not (_key(pair[0]) != _key(pair[1]) and pair[0] in known_terms):
                candidates.append({'before': pair[0], 'after': pair[1], 'kind': 'known_dictionary',
                                   # PM → PR: two short codes in the vocabulary are still a change of meaning.
                                   # cloud → Claude, canvas → Canva: the replaced word is real and may be meant.
                                   **({'requires_corroboration': True}
                                      if _short_code(*pair, known_terms) or not _looks_like(*pair) or (
                                          pair[0].isascii() and _letters(pair[0]) != _letters(pair[1]) and
                                          all(dictionary_word(word) for word in pair[0].split())) else {})})
    # More than one possible known whole term is ambiguous; do not select by luck.
    unique = {(row['before'], row['after']): row for row in candidates}
    if len(unique) == 1:
        return next(iter(unique.values()))
    if unique:
        return None
    for match in re.finditer(r'(?<![A-Za-z0-9_])[A-Za-z]{2,24}(?![A-Za-z0-9_])', after):
        pair = _fit(before, after, *match.span())
        if not pair or not pair[0].isascii() or not _name_context(after, *match.span()):
            continue
        old, new = pair
        if not any(char.isupper() for char in new) or len(new) < 3:
            continue
        edits = [op for op in difflib.SequenceMatcher(None, old.casefold(), new.casefold(), autojunk=False).get_opcodes() if op[0] != 'equal']
        distance = sum(max(i2-i1, j2-j1) for _, i1, i2, j1, j2 in edits)
        if distance <= (2 if min(len(old), len(new)) >= 8 else 1) and difflib.SequenceMatcher(None, old.casefold(), new.casefold()).ratio() >= .75:
            candidates.append({'before': old, 'after': new, 'kind': 'near_spelling_name',
                               # canvas → Canva, Tom → Tim: a real word or name may be meant.
                               **({'requires_corroboration': True}
                                  if dictionary_word(old) or _short_code(old, new, known_terms) else {})})
    if candidates:
        return candidates[0] if len(candidates) == 1 else None
    # Linear prefix/suffix bounds: repeated long dictation must not trigger a
    # quadratic whole-document SequenceMatcher on every status refresh.
    first = 0
    while first < min(len(before), len(after)) and before[first] == after[first]:
        first += 1
    suffix = 0
    while suffix < min(len(before), len(after))-first and before[-1-suffix] == after[-1-suffix]:
        suffix += 1
    last = len(after)-suffix
    # Context must close a short complete name. A shared character may be
    # outside the minimal diff (黃小名→黃小明), but arbitrary prose is not expanded.
    for start in range(max(0, first-3), first+1):
        for end in range(max(last, start+2), min(len(after), start+4)+1):
            new = after[start:end]
            if not re.fullmatch(HAN+'{2,4}', new) or not _name_context(after, start, end, chinese=True):
                continue
            pair = _fit(before, after, start, end)
            if pair and re.fullmatch(HAN+'{2,4}', pair[0]):
                candidates.append({'before': pair[0], 'after': new, 'kind': 'chinese_name_candidate'})
    if not candidates:
        return None
    candidates.sort(key=lambda row: len(row['before']) + len(row['after']))
    shortest = len(candidates[0]['before']) + len(candidates[0]['after'])
    choices = [row for row in candidates if len(row['before']) + len(row['after']) == shortest]
    return choices[0] if len(choices) == 1 else None


def _token_spans(text):
    return [match.span() for match in TOKEN.finditer(text)]


def _plain(value):
    return re.sub(r'[\s\W_]+', '', value)


def _units(value):
    return len(re.findall(HAN, value)) + 2*len(re.findall(r'[A-Za-z0-9]+', value))


def edit_hunks(before, after):
    """Each short replacement as (old_start, old_end, new_start, new_end).

    Returns None for a rewrite (too many or too large changes). Pure
    whitespace/punctuation changes and pure insertions/deletions are left out:
    they are never vocabulary, but count towards the rewrite limit.
    """
    if before == after:
        return []
    old_spans, new_spans = _token_spans(before), _token_spans(after)
    old = [before[a:b] for a, b in old_spans]
    new = [after[a:b] for a, b in new_spans]
    head = 0
    while head < min(len(old), len(new)) and old[head] == new[head]:
        head += 1
    tail = 0
    while tail < min(len(old), len(new))-head and old[-1-tail] == new[-1-tail]:
        tail += 1
    middle_old, middle_new = old[head:len(old)-tail], new[head:len(new)-tail]
    if len(middle_old) + len(middle_new) > MAX_ALIGN_TOKENS:
        return None
    if not middle_old or not middle_new or not set(middle_old) & set(middle_new):
        ops = [[head, len(old)-tail, head, len(new)-tail]]
    else:
        ops = [[i1+head, i2+head, j1+head, j2+head] for tag, i1, i2, j1, j2 in
               difflib.SequenceMatcher(None, middle_old, middle_new, autojunk=False).get_opcodes() if tag != 'equal']
    merged = []
    for op in ops:
        if merged:
            last = merged[-1]
            gap = old[last[1]:op[0]]
            # "zeda bot" → "Zeta Bot" is one name. Han changes split by a single
            # unchanged character (聲韻 → 韻律 aligns as delete 聲, keep 韻,
            # insert 律) are one word, not a deletion plus an insertion.
            whitespace = all(token.isspace() for token in gap)
            han_gap = (len(gap) == 1 and re.fullmatch(HAN, gap[0]) and
                       re.fullmatch(HAN+'*', ''.join(old[last[0]:op[1]])) and re.fullmatch(HAN+'*', ''.join(new[last[2]:op[3]])))
            if whitespace or han_gap:
                last[1], last[3] = op[1], op[3]
                continue
        merged.append(list(op))
    changed = sum(max(i2-i1, j2-j1) for i1, i2, j1, j2 in merged)
    hunks = []
    for i1, i2, j1, j2 in merged:
        os_ = old_spans[i1][0] if i1 < len(old_spans) else len(before)
        oe = old_spans[i2-1][1] if i2 > i1 else os_
        ns = new_spans[j1][0] if j1 < len(new_spans) else len(after)
        ne = new_spans[j2-1][1] if j2 > j1 else ns
        piece_old, piece_new = before[os_:oe], after[ns:ne]
        if not piece_old.strip() or not piece_new.strip() or _plain(piece_old) == _plain(piece_new) and piece_old.casefold() == piece_new.casefold():
            continue
        if _plain(piece_old) == _plain(piece_new) and _plain(piece_old).casefold() != piece_old.strip().casefold():
            continue
        hunks.append((os_, oe, ns, ne))
    if len(hunks) > MAX_HUNKS or (len(merged) > 1 and changed > .5*max(len(old), len(new))):
        return None
    return hunks


def _short_replacement(old, new):
    old, new = old.strip(), new.strip()
    for value in (old, new):
        if len(re.findall(HAN, value)) > MAX_HUNK_HAN or len(re.findall(r'[A-Za-z0-9]+', value)) > MAX_HUNK_WORDS:
            return False
        if '\n' in value:
            return False
    small, large = sorted((_units(old), _units(new)))
    return small > 0 and large <= max(3, small*2.5)


def _alnum(value):
    return len(re.findall(r'[A-Za-z0-9]', value))


def _letters(value):
    return re.sub(r'[^a-z0-9]', '', value.casefold())


def _in_vocabulary(word, known_terms):
    return _letters(word) != '' and any(_letters(term) == _letters(word) for term in known_terms)


def _looks_like(old, new):
    """figma → Canva is another product, not a misspelling: the two must look or sound alike."""
    if re.search(LATIN, old):
        return difflib.SequenceMatcher(None, _letters(old), _letters(new)).ratio() >= .5
    han = re.findall(HAN, old)
    if re.search(LATIN, new):
        return 2 <= len(han) <= MAX_HUNK_HAN and set(han) <= TRANSLITERATION
    from readings import sounds_alike
    return sounds_alike(old, new) is True


def _spaced(value):
    return re.sub(r'\s+', ' ', value.strip())


def _vocabulary_gate(term, known_terms):
    """Rules about names that are already in the vocabulary.

    A case or spacing fix the vocabulary already makes (line → Line, github →
    GitHub) needs no learned rule. A correctly spelled vocabulary name being
    replaced (Canva → Cavna Pro) is a change of mind until seen twice.
    """
    if not term or term.get('kind') == 'contextual_wording':
        return term
    exact = {_spaced(value) for value in known_terms}
    if _spaced(term['after']) in exact:
        from vocabulary import normalize_names
        if normalize_names(term['before'], [_spaced(term['after'])])[0] == _spaced(term['after']):
            return None
    if _spaced(term['before']) in exact:
        return {**term, 'one_shot': False, 'requires_corroboration': True}
    return term


def _short_code(old, new, known_terms=()):
    """PM → PR, GPU → TPU: a short Latin side is an abbreviation, never clear from one edit.

    Only a case or spacing fix into a name in the vocabulary (mcp → MCP) is exempt.
    """
    if not any(re.search(r'[A-Za-z0-9]', side) and _alnum(side) < 5 for side in (old, new)):
        return False
    return not (_letters(old) == _letters(new) and _in_vocabulary(new, known_terms))


def _latin_name_term(old, new, known_terms=()):
    """Corrections to a Latin-script name: zeda bot → Zeta Bot, 克勞德 → Claude."""
    if not NAME_PHRASE.fullmatch(new) or not re.search(LATIN, new):
        return None
    if not (re.search(r'[A-Z]', new) or re.search(r'\d', new)):
        return None
    if all(_common_english(word) for word in re.findall(r'[A-Za-z]+', new)):
        return None
    # Numbers, amounts and dates are intentions, not spellings.
    if set(old) & UNSAFE_CHARS or re.findall(r'\d+', old) != re.findall(r'\d+', new):
        return None
    if NAME_PHRASE.fullmatch(old):
        letters = lambda value: re.sub(r'[^a-z0-9]', '', value.casefold())
        if old == new or difflib.SequenceMatcher(None, letters(old), letters(new)).ratio() < .5:
            return None   # Google → GitHub is a different product, not a spelling.
        words = re.findall(r'[A-Za-z]+', old)
        # apple → Apple, Tom → Tim, hub → GitHub, cloud → Claude: the
        # replaced side is ordinary English or a given name, so it may be meant.
        one_shot = not all(_common_english(word) or dictionary_word(word) for word in words)
        # zeda bot → Zeta Bot, open ai → OpenAI: a phrase of several words that
        # spells a name already in the vocabulary is a mishearing of that name.
        # open ai → Open AI only changes case: everyday words stay words, so it waits.
        case_only_spaced = _letters(old) == _letters(new) and ' ' in new.strip()
        if (not one_shot and not case_only_spaced and len(old.split()) >= 2 and _in_vocabulary(new, known_terms) and
                difflib.SequenceMatcher(None, _letters(old), _letters(new)).ratio() >= .75):
            one_shot = True
        if _short_code(old, new, known_terms):
            one_shot = False
        return {'before': old, 'after': new, 'kind': 'observed_name', 'one_shot': one_shot,
                **({} if one_shot else {'requires_corroboration': True})}
    han = re.findall(HAN, old)
    if (2 <= len(han) <= MAX_HUNK_HAN and re.fullmatch(r'(?:[\u4e00-\u9fff]|[A-Za-z0-9]+| )+', old) and
            set(han) <= TRANSLITERATION and not any(prose in old for prose in COMMON_PROSE)):
        if _short_code(old, new, known_terms):
            return {'before': old, 'after': new, 'kind': 'observed_name', 'one_shot': False,
                    'requires_corroboration': True}
        return {'before': old, 'after': new, 'kind': 'observed_name', 'one_shot': True}
    return None


def _homophone_term(before, after, start, old_end, end):
    """克制化 → 客製化: a misheard Han word corrected to one that sounds alike.

    Readings come from the system transliterator (readings.py). Without it,
    only a same-length word that keeps one of its own characters qualifies.
    """
    from readings import is_word, sounds_alike
    old, new = before[start:old_end], after[start:end]
    if len(old) != len(new) or not 2 <= len(old) <= 4:
        return None
    changed = [(a, b) for a, b in zip(old, new) if a != b]
    # A single changed character (他/她, 的/得, 在/再) never counts at once.
    if len(changed) < 2 or set(''.join(a+b for a, b in changed)) & (UNSAFE_CHARS | PRONOUNS):
        return None
    alike = sounds_alike(old, new)
    if alike is False or (alike is None and not any(a == b for a, b in zip(old, new))):
        return None
    known_word = _known_word
    # The changed part was already an everyday word (材質, 痊癒): only a
    # correction into a known word (克制化 → 客製化) is clear enough at once.
    core_is_word = known_word(old)
    options = []
    for left in range(0, 3):
        for right in range(0, 3):
            ws, we = start-left, end+right
            if we-ws > 4 or ws < 0 or we > len(after):
                continue
            extra = after[ws:start] + after[end:we]
            if any(not re.fullmatch(HAN, char) or char in FUNCTION_CHARS for char in extra):
                continue
            word_old = before[ws:start] + old + before[old_end:old_end+right]
            word_new = after[ws:we]
            # Changing one real word into another real word: cannot tell which is right.
            if known_word(word_old) or any(prose in word_old for prose in COMMON_PROSE):
                continue
            if core_is_word and not known_word(word_new):
                continue
            if _protected_at(after, ws, we) or _name_context(after, ws, we, chinese=True):
                continue
            options.append((we-ws, not known_word(word_new), -right, word_old, word_new))
    if not options:
        return None
    options.sort()
    _, _, _, word_old, word_new = options[0]
    return {'before': word_old, 'after': word_new, 'kind': 'observed_homophone', 'one_shot': True}


def _one_shot_term(before, after, start, end, known_terms=()):
    old_end = len(before) - (len(after) - end)
    if old_end < start or _protected_at(before, start, old_end) or _protected_at(after, start, end):
        return None
    old, new = before[start:old_end].strip(), after[start:end].strip()
    if not old or not new:
        return None
    for text, (a, b) in ((before, (start, old_end)), (after, (start, end))):
        if re.search(r'[A-Za-z0-9_]', text[a-1:a] if a else '') or re.search(r'[A-Za-z0-9_]', text[b:b+1]):
            if re.search(r'[A-Za-z0-9]', text[a:b][:1] + text[a:b][-1:]):
                return None   # never carve a name out of a larger identifier
    if re.search(LATIN, new):
        return _latin_name_term(old, new, known_terms)
    if re.fullmatch(HAN+'+', old) and re.fullmatch(HAN+'+', new):
        return _homophone_term(before, after, start, old_end, end)
    return None


def _derive_one(before, after, known_terms):
    term = derive_term(before, after, known_terms)
    if term:
        return term
    first = 0
    while first < min(len(before), len(after)) and before[first] == after[first]:
        first += 1
    suffix = 0
    while suffix < min(len(before), len(after))-first and before[-1-suffix] == after[-1-suffix]:
        suffix += 1
    # Extend to whole tokens so a partial Latin word is never judged.
    start, end = first, len(after)-suffix
    while start > 0 and re.fullmatch(r'[A-Za-z0-9]', after[start-1]) and (start-1 < len(before) and before[start-1] == after[start-1]):
        start -= 1
    while end < len(after) and re.fullmatch(r'[A-Za-z0-9]', after[end]):
        end += 1
    return _one_shot_term(before, after, start, end, known_terms) or derive_contextual_term(before, after)


@lru_cache(maxsize=512)
def _derive_terms_cached(before, after, known_terms):
    if not after.strip() or before == after:
        return ()
    hunks = edit_hunks(before, after)
    if not hunks:
        return ()
    terms, seen = [], {}
    for os_, oe, ns, ne in hunks:
        if not _short_replacement(before[os_:oe], after[ns:ne]):
            continue
        # Judge this replacement alone, with every other correction applied.
        local_before = after[:ns] + before[os_:oe] + after[ne:]
        term = _vocabulary_gate(_derive_one(local_before, after, known_terms), known_terms)
        if not term:
            continue
        key = _scope_key(term)
        if key in seen:
            if _key(seen[key]['after']) != _key(term['after']):
                seen[key]['_ambiguous'] = True
            continue
        seen[key] = term
        terms.append(term)
    return tuple(json.dumps(term, ensure_ascii=False, sort_keys=True) for term in terms if not term.get('_ambiguous'))


def derive_terms(before, after, known_terms=()):
    """Every safe correction in one observed edit; a rewrite yields none."""
    known = tuple(sorted({term for term in known_terms if isinstance(term, str)}))
    return [json.loads(value) for value in _derive_terms_cached(before, after, known)]


@lru_cache(maxsize=512)
def _hunk_changes(before, after):
    """(old, new) for each short replacement; used to notice a learned word being changed again."""
    return tuple((before[a:b].strip(), after[c:d].strip()) for a, b, c, d in (edit_hunks(before, after) or []))


def _norm(value):
    return re.sub(r'\s+', '', value).casefold()


def _overlap(first, second):
    first, second = _norm(first), _norm(second)
    return bool(first) and bool(second) and (first in second or second in first)


def _reverses(old, new, term):
    """Does this edit turn the learned spelling back into the original one?

    The changed part must map onto the rule as a whole word (Latin) or at least
    two characters at the same position (Han); sharing one character is not it.
    """
    before, after = term['before'], term['after']
    if re.sub(r'\s+', '', new) == re.sub(r'\s+', '', after):
        return False
    o, n, a, b = _norm(old), _norm(new), _norm(after), _norm(before)
    if not o or not a:
        return False
    if o == a and n == b:
        return True
    at = o.find(a)
    if at >= 0 and n == o[:at] + b + o[at+len(a):]:
        return True   # the edit also covered some surrounding text
    if re.search(LATIN, after):
        old_words, after_words, before_words = old.split(), after.split(), before.split()
        if len(after_words) == len(before_words) > 1 and len(old_words) == 1:
            return any(word.casefold() == o and _norm(before_words[i]) == n for i, word in enumerate(after_words))
        return False
    if len(o) >= 2 and len(a) == len(b) and re.fullmatch(HAN+'+', a) and re.fullmatch(HAN+'+', b):
        start = a.find(o)
        while start >= 0:
            if b[start:start+len(o)] == n:
                return True
            start = a.find(o, start+1)
    return False


def _han_edge_ok(text, start, end, transliterated):
    """A Han replacement must cover whole words: 克制化 not inside 克制化學."""
    from readings import word_boundaries
    left, right = text[start-1:start], text[end:end+1]
    if transliterated and (left in TRANSLITERATION or right in TRANSLITERATION):
        return False   # 克勞德斯基, 賈維斯特 are longer names
    edges = word_boundaries(text)
    if edges is not None:
        return start in edges and end in edges
    loose = lambda char: (not char or char.isspace() or (char.isascii() and char.isalnum()) or
                          unicodedata.category(char)[0] in 'PZS')
    return loose(left) and loose(right)


class AutomaticEdits:
    def __init__(self, data_dir, known_terms=()):
        self.root = Path(data_dir).expanduser()
        self.path = self.root/'automatic-edits.json'
        # Keep the caller's list: words added to the vocabulary while the
        # engine runs are known terms immediately, without a restart.
        self._known_source = known_terms

    @property
    def known_terms(self):
        return tuple(value for value in self._known_source if isinstance(value, str))

    def _read(self):
        if self.root.is_symlink():
            raise ValueError('自動用詞記憶目錄不可是符號連結')
        try:
            fd = os.open(self.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return {'schema_version':1, 'observations':[], 'tombstones':[]}
        try:
            with os.fdopen(fd, 'rb') as handle:
                info = os.fstat(handle.fileno())
                if not stat.S_ISREG(info.st_mode) or info.st_size > MAX_BYTES:
                    raise ValueError('Unsafe state')
                raw = handle.read(MAX_BYTES+1)
            if len(raw) > MAX_BYTES:
                raise ValueError('Oversized state')
            data = json.loads(raw)
            if not isinstance(data, dict) or data.get('schema_version') != 1 or not isinstance(data.get('observations'), list) or len(data['observations']) > MAX_OBSERVATIONS or not isinstance(data.get('tombstones'), list):
                raise ValueError('Invalid state')
            ids = set()
            for identifier in data['tombstones']:
                if session_id(identifier) != identifier:
                    raise ValueError('Noncanonical tombstone')
                ids.add(session_id(identifier))
            for row in data['observations']:
                if not isinstance(row, dict) or session_id(row.get('id')) in ids or session_id(row['id']) != row['id']:
                    raise ValueError('Duplicate observation')
                ids.add(row['id'])
                if session_id(row.get('origin_id')) != row['origin_id']:
                    raise ValueError('Noncanonical origin')
                self._validate_text(row.get('before'), row.get('after'))
                if row.get('source') not in ('app_edit','pasted_edit') or not isinstance(row.get('app'), str) or len(row['app']) > 200 or not isinstance(row.get('created'), str):
                    raise ValueError('Invalid observation')
            return data
        except (OSError, ValueError, TypeError, RecursionError):
            raise ValueError('自動用詞記憶無法讀取，請保留檔案並檢查 automatic-edits.json') from None

    @staticmethod
    def _validate_text(before, after):
        if not isinstance(before, str) or not before.strip() or not isinstance(after, str) or max(len(before), len(after)) > MAX_TEXT:
            raise ValueError(f'只接收本次口述片段，修改前後各最多 {MAX_TEXT} 字；修改後可為空白')

    @contextmanager
    def _locked(self):
        if self.root.is_symlink():
            raise ValueError('自動用詞記憶目錄不可是符號連結')
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        self.root.chmod(0o700)
        fd = os.open(self.root/'automatic-edits.lock', os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                raise ValueError('自動用詞記憶鎖定檔無效')
            os.fchmod(fd, 0o600)
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)

    def _write(self, data):
        encoded = json.dumps(data, ensure_ascii=False, indent=2).encode()
        if len(encoded) > MAX_BYTES:
            raise ValueError('自動用詞記憶達到本機容量上限，未加入新觀察')
        temporary = self.root/f'.automatic-edits-{uuid.uuid4().hex}.json'
        try:
            with temporary.open('xb') as handle:
                temporary.chmod(0o600)
                handle.write(encoded)
            os.replace(temporary, self.path)
        finally:
            temporary.unlink(missing_ok=True)

    @staticmethod
    def _accepted(row):
        accepted = row.get('accepted_terms')
        if isinstance(accepted, list):
            return [value for value in accepted if isinstance(value, dict)]
        return [row['accepted_term']] if isinstance(row.get('accepted_term'), dict) else []

    def _status(self, data):
        known = self.known_terms
        terms = {row['id']: derive_terms(row['before'], row['after'], known) for row in data['observations']}
        groups = {}
        for row in data['observations']:
            for term in terms[row['id']]:
                groups.setdefault(_scope_key(term), []).append((row, term))
        stamp = lambda row: row.get('updated') or row['created']
        # Spellings this person settled on in some edit: replacing one of them
        # (Canva → Cavna Pro) is a change of mind until a second dictation says so.
        settled = {}
        for row in data['observations']:
            for term in terms[row['id']]:
                settled.setdefault(_spaced(term['after']), set()).add(row['id'])
        active, candidate_keys, conflicts, provisional = [], set(), set(), 0
        for key, entries in groups.items():
            by_target = {}
            for row, term in entries:
                by_target.setdefault(_key(term['after']), set()).add(row['origin_id'])
            origins = {row['origin_id'] for row, _ in entries}
            winners = entries
            if len(by_target) > 1:
                # Contradicting corrections switch the word off. Only clearly
                # more independent evidence for one spelling brings it back.
                ranked = sorted(by_target.items(), key=lambda item: -len(item[1]))
                best, runner = len(ranked[0][1]), len(ranked[1][1])
                if best >= max(3, 2*runner+1):
                    winners = [(row, term) for row, term in entries if _key(term['after']) == ranked[0][0]]
                    origins = ranked[0][1]
                else:
                    winners = []
            if not winners:
                state, reason = 'conflict', 'contradicting_observations'
                conflicts.add(key)
            else:
                ids = {row['id'] for row, _ in entries}
                latest = max(stamp(row) for row, _ in winners)
                target = winners[-1][1]
                # Another edit that turns the learned spelling back (or, later,
                # into something else) disputes the rule, whichever came first.
                # Only two fresh dictations agreeing on it afterwards restore it.
                reversed_by, changed_by = [], []
                for row in data['observations']:
                    if row['id'] in ids:
                        continue
                    changes = _hunk_changes(row['before'], row['after'])
                    if any(_reverses(old, new, target) for old, new in changes):
                        reversed_by.append(stamp(row))
                    elif (target.get('kind') != 'contextual_wording' and stamp(row) > latest and
                          len(re.findall(word_pattern(target['after']), row['before'])) > len(re.findall(word_pattern(target['after']), row['after'])) and
                          any(_overlap(old, target['after']) for old, _ in changes)):
                        changed_by.append(stamp(row))
                disputes = reversed_by + changed_by
                restored = False
                if disputes:
                    fresh = {row['origin_id'] for row, _ in winners if stamp(row) > max(disputes)}
                    restored = len(fresh) >= 2
                changed_later = bool(disputes) and not restored
                explicit = any(_fingerprint(term) in self._accepted(row) for row, term in winners)
                kinds = {term['kind'] for _, term in winners}
                needs_repeat = any(term.get('requires_corroboration') or settled.get(_spaced(term['before']), set()) - {row['id']}
                                   for row, term in winners)
                one_shot = any(term.get('one_shot') for _, term in winners)
                if changed_later:
                    reason = 'disputed_reversal' if reversed_by else 'changed_after_learning'
                elif restored:
                    reason = 'independent_origins'
                else:
                    reason = ('explicit_term_accept' if needs_repeat and explicit else
                              'independent_origins' if needs_repeat and len(origins) >= 2 else
                              'needs_corroboration' if needs_repeat else
                              'same_context_only' if 'contextual_wording' in kinds else 'explicit_term_accept' if explicit else 'known_dictionary' if 'known_dictionary' in kinds
                              else 'near_spelling_name' if 'near_spelling_name' in kinds else 'independent_origins' if len(origins) >= 2
                              else 'provisional_one_edit' if one_shot else 'needs_corroboration')
                state = ('conflict' if changed_later else 'candidate' if reason == 'needs_corroboration' else 'active')
                if state == 'candidate': candidate_keys.add(key)
                if state == 'conflict': conflicts.add(key)
            for row, term in entries:
                won = any(row is winner for winner, _ in winners)
                term.update(state=state if won or state == 'conflict' else 'conflict',
                            activation_reason=reason if won or state == 'conflict' else 'contradicting_observations',
                            origin_count=len(origins), provisional=reason == 'provisional_one_edit')
            if state == 'active':
                term = winners[-1][1]
                provisional += reason == 'provisional_one_edit'
                active.append({**term, 'session_ids':[row['id'] for row, _ in winners], 'source':'observed_dictation_edit',
                               'last_seen':max(stamp(row) for row, _ in winners)})
        observations = []
        for row in reversed(data['observations']):
            observations.append({key:row[key] for key in ('id','origin_id','before','after','source','app','created')} | {'terms':terms[row['id']]})
        return {'available':True, 'observations':observations, 'active_terms':sorted(active, key=lambda row:len(row['before']), reverse=True),
                'candidate_count':len(candidate_keys), 'active_count':len(active), 'conflict_count':len(conflicts),
                'provisional_count':provisional,
                'source':'observed_dictation_edits', 'corroboration':'distinct_origin_id',
                'note':'只觀察本次口述後的用詞修正；未認證整段文風，未微調模型'}

    def _signature(self):
        try:
            info = os.stat(self.path, follow_symlinks=False)
            return (info.st_mtime_ns, info.st_size, info.st_ino, self.known_terms)
        except FileNotFoundError:
            return (None, self.known_terms)

    def _current(self):
        """Derived status, recomputed only when the file or the known words change."""
        signature = self._signature()
        cached = getattr(self, '_cache', None)
        if cached and cached[0] == signature:
            return cached[1]
        result = self._status(self._read())
        if self._signature() == signature:
            self._cache = (signature, result)
        return result

    def _remember(self, data):
        """Status right after this process wrote the file; the next apply reuses it."""
        result = self._status(data)
        self._cache = (self._signature(), result)
        return copy.deepcopy(result)

    def status(self):
        try:
            return copy.deepcopy(self._current())
        except (OSError, ValueError):
            return {'available':False, 'observations':[], 'active_terms':[], 'candidate_count':0, 'active_count':0,
                    'warning':'自動用詞記憶無法安全讀取，目前不套用自動修正'}

    def observe(self, args):
        identifier = session_id(args.get('session_id'))
        origin = session_id(args.get('origin_id', identifier))
        before, after, source, app = (args.get(key) for key in ('before','after','source','app'))
        self._validate_text(before, after)
        if source not in ('app_edit','pasted_edit') or not isinstance(app, str) or len(app) > 200:
            raise ValueError('修改來源只接受 app_edit／pasted_edit，並提供有限長度的 app 名稱')
        if after.strip() and len(after) > max(len(before)*2, len(before)+80):
            raise ValueError('修改範圍超出本次口述，未記錄其他文件內容')
        with self._locked():
            data = self._read()
            if identifier in data['tombstones']:
                return {**self._status(data), 'notice':'這次觀察已忘記，不會重新加入'}
            previous = next((row for row in data['observations'] if row['id'] == identifier), None)
            if previous and (previous['before'] != before or previous['origin_id'] != origin):
                raise ValueError('同一次觀察的原稿與錄音來源不可改變')
            now = datetime.now(timezone.utc).isoformat()
            row = {'id':identifier, 'origin_id':origin, 'before':before, 'after':after, 'source':source,
                   'app':app, 'created':previous['created'] if previous else now, 'updated':now}
            if previous:
                current = [_fingerprint(term) for term in derive_terms(before, after, self.known_terms)]
                kept = [value for value in self._accepted(previous) if value in current]
                if kept:
                    row['accepted_terms'] = kept
            data['observations'] = [entry for entry in data['observations'] if entry['id'] != identifier] + [row]
            expired = data['observations'][:-MAX_OBSERVATIONS]
            data['observations'] = data['observations'][-MAX_OBSERVATIONS:]
            # Only UUIDs survive forgetting/retention; never forgotten text.
            data['tombstones'] = list(dict.fromkeys(data['tombstones'] + [entry['id'] for entry in expired]))
            self._write(data)
            return self._remember(data)

    def forget(self, identifier):
        identifier = session_id(identifier)
        with self._locked():
            data = self._read()
            data['observations'] = [row for row in data['observations'] if row['id'] != identifier]
            data['tombstones'] = list(dict.fromkeys(data['tombstones'] + [identifier]))
            self._write(data)
            return self._remember(data)

    def accept(self, identifier):
        identifier = session_id(identifier)
        with self._locked():
            data = self._read()
            status = self._status(data)
            item = next((row for row in status['observations'] if row['id'] == identifier), None)
            usable = [term for term in (item or {}).get('terms', []) if term['state'] != 'conflict']
            if not usable:
                raise ValueError('只有安全且沒有衝突的單詞候選能被接受')
            row = next(row for row in data['observations'] if row['id'] == identifier)
            row.pop('accepted_term', None)
            row['accepted_terms'] = [_fingerprint(term) for term in usable]
            self._write(data)
            return self._remember(data)

    def apply(self, text, blocked_terms=(), skip_kinds=()):
        # skip_kinds：會議逐字稿只套拼法，不套 contextual_wording 這種改寫說法的規則；口述不傳，行為不變。
        blocked = {_key(word) for word in blocked_terms}
        try:
            current = self._current()['active_terms']
        except (OSError, ValueError):
            current = []
        terms = [row for row in current if _key(row['before']) not in blocked and _key(row['after']) not in blocked
                 and row.get('kind') not in skip_kinds]
        if not terms:
            return text, []
        counts = {}
        protected = _protected_spans(text)
        proposals = []
        for index, row in enumerate(terms):
            for match in re.finditer(word_pattern(row['before']), text, flags=re.IGNORECASE):
                if any(a < match.end() and match.start() < b for a, b in protected):
                    continue
                if match.group(0) == row['after']:
                    continue   # already spelled the way the user wants
                if row['before'].isascii():
                    left, right = text[match.start()-1:match.start()], text[match.end():match.end()+1]
                    following = text[match.end()+1:match.end()+2]
                    if left in LINK_CHARS or (right in LINK_CHARS and following and not following.isspace()):
                        continue   # cavna@x.com, ~/cavna/x, cavna.js, a.cavna
                elif row.get('kind') != 'contextual_wording':
                    transliterated = row.get('kind') == 'observed_name'
                    if not _han_edge_ok(text, match.start(), match.end(), transliterated):
                        continue   # 克制化學, 克勞德斯基, 賈維斯特
                if row.get('kind') == 'contextual_wording':
                    left, right = row['left_context'], row['right_context']
                    if not (text[max(0, match.start()-len(left)):match.start()] == left and
                            text[match.end():match.end()+len(right)] == right):
                        continue
                    start, end = match.start()-len(left), match.end()+len(right)
                    if row.get('sentence_start') and start > 0 and not re.fullmatch(SENTENCE_BREAK, text[start-1]):
                        continue
                    if row.get('sentence_end') and end < len(text) and not re.fullmatch(SENTENCE_BREAK, text[end]):
                        continue
                elif row.get('kind') in OBSERVED_KINDS:
                    # Learned from the user's own edit of a misheard word; the
                    # wrong form is not ordinary text, so no naming grammar.
                    pass
                elif not row['before'].isascii():
                    # Chinese names need naming grammar at this occurrence;
                    # e.g. 原生 -> 原聲 must not rewrite 原生功能.
                    prospective = text[:match.start()] + row['after'] + text[match.end():]
                    end = match.start() + len(row['after'])
                    chinese = not row['after'].isascii()
                    if not _name_context(prospective, match.start(), end, chinese=chinese):
                        continue
                    if chinese and text[match.end():].lstrip().startswith('的'):
                        continue
                proposals.append((match.start(), match.end(), row['after'], index))
        # Resolve all overlapping ranges before writing any replacement. A
        # longer name must not silently win over another applicable correction.
        clusters = []
        for proposal in sorted(proposals):
            if clusters and proposal[0] < clusters[-1][0]:
                clusters[-1][1].append(proposal)
                clusters[-1][0] = max(clusters[-1][0], proposal[1])
            else:
                clusters.append([proposal[1], [proposal]])
        parts, cursor = [], 0
        for _, entries in clusters:
            if len({(a, b, value) for a, b, value, _ in entries}) != 1:
                continue
            start, end, value, index = entries[0]
            parts.extend((text[cursor:start], value))
            cursor = end
            counts[index] = counts.get(index, 0) + 1
        parts.append(text[cursor:])
        result = ''.join(parts)
        applied = [{**terms[index], 'count':count} for index,count in counts.items()]
        return result, applied
