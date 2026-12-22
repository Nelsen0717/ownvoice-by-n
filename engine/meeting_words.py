"""會議逐字稿與筆記的「名字與詞」整理：只套使用者個人字庫的固定替換與名稱寫法，跟口述同一份來源。

口述的規則那一段（server.Engine._rule_pass ＋ normalize_names）裡，會議只拿「換字」的部分，順序也一樣：
1. 固定替換（內建＋ vocabulary.local.json 的 replacements）
2. 從使用者改字學到的拼法（automatic-edits.json；不含 contextual_wording 這種限定前後文的改寫說法）
3. 使用者明確存下的修正範例裡推得出的名稱修正
4. 英文名稱的大小寫與空白（normalize_names），保護清單跟口述相同（replacement_guards）

不做：改寫說法、刪贅詞、停頓換逗號、模型改寫、近音名稱建議（那些會改到句子或要模型判斷）。
網址、程式碼、引號裡的字一律不動（spoken_cleanup.map_unprotected）。口述那條路一行都沒改。
"""
import re

from spoken_cleanup import map_unprotected
from vocabulary import normalize_names


def make_fixer(vocabulary, automatic_edits=None, manual_corrections=(), guards=()):
    """回傳 fix(text) → (text, 套用紀錄)。任何一步出錯就回原文。"""
    replacements = dict(vocabulary.get("replacements") or {})
    terms = list(vocabulary.get("terms") or [])
    manual = [row for row in manual_corrections or () if row.get("before") and row.get("after")]
    blocked = [v for row in manual for v in (row["before"], row["after"])]

    def fix(text):
        if not text or not text.strip():
            return text, []
        try:
            applied = []

            def replace(segment):
                for before, after in replacements.items():
                    if before and before in segment:
                        applied.append({"before": before, "after": after, "kind": "replacement", "count": segment.count(before)})
                        segment = segment.replace(before, after)
                return segment
            out = map_unprotected(text, replace)
            if automatic_edits is not None:
                out, learned = automatic_edits.apply(out, blocked_terms=blocked, skip_kinds=("contextual_wording",))
                applied += learned
            for row in manual:
                pattern = re.escape(row["before"])
                if row["before"].isascii():
                    pattern = r"(?<![A-Za-z])" + pattern + r"(?![A-Za-z])"
                count = 0

                def apply_manual(segment, pattern=pattern, after=row["after"]):
                    nonlocal count
                    value, found = re.subn(pattern, lambda _: after, segment)
                    count += found
                    return value
                out = map_unprotected(out, apply_manual)
                if count:
                    applied.append({**row, "count": count})
            # 保護清單跟口述一模一樣：修正範例兩邊＋replacement_guards＋學到的拼法與修正範例實際套用到的兩邊
            # （口述的固定替換在 conservative_cleanup 裡做、不進套用紀錄，所以這裡的固定替換也不加進保護清單）
            protected = blocked + list(guards) + [v for row in applied if row.get("kind") != "replacement" for v in (row["before"], row["after"])]
            out, names = normalize_names(out, terms, blocked=protected)
            return out, applied + names
        except Exception:
            return text, []
    return fix


def fixer_from_engine(engine):
    """用 server.Engine 已經載入的字庫、學到的拼法與修正範例（唯讀）組出 fix。"""
    import server
    try:
        manual = engine.learning.vocabulary_corrections(engine.vocabulary["terms"])
    except Exception:
        manual = []
    return make_fixer(engine.vocabulary, getattr(engine, "automatic_edits", None), manual, server.replacement_guards(engine.vocabulary))
