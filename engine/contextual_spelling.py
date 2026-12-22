"""Evidence-backed ASR spelling proposals, never unconditional replacements.

Each proposal needs an audio source, nearby domain evidence, and a separate
local-model agreement. Typed text, quotations and deliberate naming are exempt.
Extend the catalog only with an observed confusion and negative examples.
"""
import re
import json
from spoken_cleanup import protected_spans


def _literal_match(text, word):
    return any(a < match.end() and match.start() < b
               for match in re.finditer(re.escape(word), text)
               for a, b in protected_spans(text))

SOFTWARE_CONTEXT = re.compile(r"App|app|Typeless|介面|螢幕|浮窗|視窗|游標|快捷鍵")
LITERAL_CONTEXT = re.compile(r'[「」『』“”"`]|(?:叫做|叫作|取名|命名|書名|人名|詞名|這個詞|這三個字|故意|寫成|改成|原文|拼字|字面)')


def spelling_proposal(text, source):
    if source not in {"microphone", "imported"} or len(text) > 480:
        return None
    # One recorded failure: /li/ at the end of 狀態列 was decoded as 力.
    # A short compound alone is not enough to establish the software meaning.
    before, after = "狀態力", "狀態列"
    if text.count(before) != 1 or LITERAL_CONTEXT.search(text) or _literal_match(text, before):
        return None
    index = text.index(before)
    context = text[max(0, index - 80):index + 160]
    if not SOFTWARE_CONTEXT.search(context) or not re.search(r"大|小|遮|擋|顯示|上方|底下|高度|寬度", context):
        return None
    return {"before": before, "after": after, "kind": "software_term"}


def spelling_messages(original, proposal):
    return [
        {"role": "system", "content": "判斷台灣繁體中文語音辨識的錯字。只核對指定詞與上下文。明確是軟體介面的狀態列，才能答「是」；不確定、引述或刻意命名答「否」。只輸出是或否，不重寫句子。"},
        {"role": "user", "content": json.dumps({"原文": original, "辨識詞": proposal["before"], "候選詞": proposal["after"]}, ensure_ascii=False)},
    ]


def accept_spelling(original, decision, proposal):
    """A strict yes only permits the already scoped lexical substitution.

    Never use generated prose as the output, even when it includes a yes.
    """
    if decision.strip() != "是" or _literal_match(original, proposal["before"]):
        return original, []
    return original.replace(proposal["before"], proposal["after"], 1), [proposal]
