"""會議記錄的新整理（0.9.19）：在「每 3.5 分鐘的重點」之後多一步，整理出
這一場在談什麼（概述）、說定的事、誰說要做什麼、照議題分的重點、還沒談完的問題。

存在 notes.json 的 outline 這一格（一個人講、舊版整理、還沒整理的場次沒有這一格）：
  {"version": 1, "ok": true, "overview", "overview_how": "model"|"titles_only",
   "said":  [{"id": "said-1", "seg", "start", "end", "source", "quote", "topic"}]            最多 7 條
   "todo":  [{"id": "todo-1", "seg", "start", "end", "source", "quote", "who": {"line_speaker": true}|{"name"},
              "when"（有講才有）, "done", "topic"}]                                          最多 15 條
   "topics":[{"title", "start", "end", "points": [{"text", "at", "src": [[開始, 結束, 哪條聲音]]}],
              "from": {"points": [舊重點攤平後第幾點], "actions": [notes.actions 第幾條]}}]
   "open":  [{"text", "at", "topic"}]                                                         最多 5 條
   "removed": [{"kind", "start", "source", "quote"}]}
做不成：{"version": 1, "ok": false, "why": "一句白話"}。

原則：
- 說定的事與誰說要做什麼，畫面上顯示的是逐字稿那一句的原字（quote），不是模型改寫的字；模型只負責「找」，
  找到的每一條都要過程式核對（行號存在、字對得上、那一句真的有講定或接下的說法、模型再看一次那一句、人是誰）。
  寧可少列，不列假的。quote 是逐字稿的複本：改字（整場取代、改這句、套用寫法、復原）時由這裡同步。
- 議題怎麼切：同一個整理模型的隱藏層當向量（不另外載模型），相鄰幾塊的相似度掉下去的地方切開。
  不到 MIN_BLOCKS 塊（約 20 分鐘）的會不切，整場一個議題。
- 議題標題與重點、還沒談完的問題由模型寫，但每一點要標根據哪幾條舊重點，程式核對那幾條存在、字對得上、
  沒有來源沒有的數字英文、沒有多出來源沒有的「要求、負責…」這類字；只根據待辦候選的點不要。
- 概述只講談了什麼，不寫結論（結論只放在「說定的事」）。
"""
import contextlib
import hashlib
import json
import re
import time
from pathlib import Path

import meeting

VERSION = 1
PROMPT_VERSION = "outline-2"   # 找說定與接下的規則改了就換，舊的快取不再用
STEP_NAME = "整理說定的事與議題"
MIN_BLOCKS = 6
MIN_TOPIC_BLOCKS = 4
DEPTH_MIN = 0.7
MAX_SAID, MAX_TODO, MAX_OPEN, MAX_POINTS = 7, 15, 5, 5
EMBED_CHARS = 1500
SECTION = {"overview": "這一場在談什麼", "topic": "議題", "points": "議題", "open": "還沒談完的"}

SYSTEM = "你是會議記錄的整理助手。只能使用給你的內容，不加入沒有出現的資訊或評論。一律使用台灣繁體中文。"

ACT_CUE = re.compile(r"我來|我會去|我去|我先|我負責|交給你|交給他|麻煩你|你來|你負責|你去|你幫|幫我|下週|下禮拜|明天|回去|趕一下|落下來|落出來|"
                     r"禮拜[一二三四五]|週[一二三四五]|之前給|找時間|我回去|我再")
DEC_CUE = re.compile(r"決定|(?<!不)確定|就這樣|定案|拍板|共識|就照|就先這樣|那就這麼")
STRONG_DEC = re.compile(r"同意|有共識|就這麼決定|拍板|就這樣")
TEMPLATE = re.compile(r"^[（(].*[）)]$|人名|要做的事|什麼時候")
GENERIC_TASK = re.compile(r"^(要)?(做的事|看法|處理|講話|確認|討論|未定|無)$")
NO_PERSON = ("未定", "無", "有人", "大家", "我們", "團隊", "誰", "對方", "不明", "你們", "他們", "說話的人")
VAGUE_END = re.compile(r"(議題|策略|規劃|討論|發展|計劃|計畫|相關|事項|探討|方向)$")
CONCLUDE = re.compile(r"決定|確定|最後|定案|拍板|結論|共識")
OBLIGE = ("要求", "必須", "指派", "命令", "負責", "決定", "確定")
TIME_WORD = re.compile(r"今天|明天|後天|下週[一二三四五六日]?|下禮拜[一二三四五六日]?|下星期[一二三四五六日]?|這週[一二三四五六日]?|"
                       r"週[一二三四五六日]|禮拜[一二三四五六日]|星期[一二三四五六日]|月底|年底|月初|"
                       r"\d{1,2}\s*月\s*\d{1,2}\s*[日號]|[一二三四五六七八九十]{1,3}月[一二三四五六七八九十]{1,3}[日號]|\d{1,2}\s*[日號]之前")
COND = re.compile(r"如果|假如|要是|若是|的話|就可以|才可以")
COND_BEFORE = re.compile(r"如果|假如|要是|的話|才可以")
IF_WORD = re.compile(r"如果|假如|要是|若是|的話")
CITE = re.compile(r"〔([^〕]*)〕|\[([^\]]*)\]|【([^】]*)】")


class OutlineError(Exception):
    """這一步做不成：訊息是給人看的一句話。"""


# ---------------------------------------------------------------- 小工具

def short_clock(seconds):
    s = max(0, int(seconds or 0))
    return f"{s // 3600}:{s % 3600 // 60:02d}:{s % 60:02d}" if s >= 3600 else f"{s // 60}:{s % 60:02d}"


def bigrams(text):
    t = re.sub(r"[\s，。、；：「」『』（）()！？,.!?:;\-]", "", text or "")
    return {t[i:i + 2] for i in range(len(t) - 1)}


def overlap(a, b):
    """a 的兩字組有幾成出現在 b 裡。"""
    x = bigrams(a)
    return len(x & bigrams(b)) / max(1, len(x))


def _sentences(text):
    return [s for s in re.split(r"(?<=[。！？?!])", text or "") if s.strip()]


class _Model:
    """包一層：算呼叫次數、清掉思考標記、轉成台灣繁體。"""

    def __init__(self, generate, convert):
        self.generate, self.convert, self.calls = generate, convert, 0

    def __call__(self, user, max_tokens):
        self.calls += 1
        raw = self.generate(SYSTEM, user, max_tokens)
        return meeting.to_traditional(meeting.strip_model_output(raw), self.convert)


# ---------------------------------------------------------------- 每一塊：說定的事與有人接下的事

def block_rows(paragraphs, block, display):
    """這一塊的逐字稿，一段一行，帶說話人（記錄上的稱呼）。"""
    rows = []
    for p in paragraphs:
        if p.get("failed") or not isinstance(p.get("text"), str):
            continue
        if p["start"] < block["end"] and p["end"] > block["start"] and p["start"] >= block["start"] - 1:
            rows.append({"who": display.get(p.get("speaker")) or "", "speaker": p.get("speaker"), "text": p["text"],
                         "start": p["start"], "end": p["end"], "source": p.get("source")})
    return rows


def extract_prompt(rows):
    listed = "\n".join(f"［{i}］{r['who'] or '說話的人'}：{r['text']}" for i, r in enumerate(rows, 1))
    return ("以下是會議逐字稿的一小段，每行開頭有行號和說話的人。請只找兩種東西：\n"
            "一、講定的事：有人拍板、或大家同意就這樣做。只是提議、討論、舉例、提問，都不算。\n"
            "二、有人接下的事：某個人說自己會去做，或被點名請他去做的一件具體的事。\n"
            "大部分的段落兩種都沒有，那就只回覆「無」。有的話格式固定如下，一件一行，句尾一定要用〔〕標出根據的行號：\n"
            "決定：講定的內容〔行號〕\n"
            "待辦：人｜要做的事｜什麼時候〔行號〕\n"
            "例如：待辦：（人名）｜（要做的事）｜（時間）〔5〕\n"
            "人寫逐字稿裡的稱呼，說自己要做的就寫那一行開頭的說話人；什麼時候沒講就寫「未定」。只輸出這些行。\n\n"
            "【逐字稿】\n" + listed)


def parse_extract(raw):
    out = []
    for line in (raw or "").splitlines():
        line = line.strip(" -•")
        kind = "decision" if line.startswith("決定") else "action" if line.startswith("待辦") else None
        if not kind:
            continue
        body = re.sub(r"^(決定|待辦)\s*[:：]\s*", "", line)
        cites = [int(x) for g in re.findall(r"[〔［\[]([\d,，、\s]+)[〕］\]]", body) for x in re.findall(r"\d+", g)]
        body = re.sub(r"[〔［\[][^〕］\]]*[〕］\]]", "", body).strip().rstrip("。")
        if not body or body == "無":
            continue
        if kind == "decision":
            out.append({"kind": kind, "text": body, "lines": cites})
        else:
            parts = [x.strip() for x in re.split(r"[｜|]", body)]
            if len(parts) == 1 and re.match(r"^[^：:]{1,12}[：:]", body):
                parts = [x.strip() for x in re.split(r"[：:]", body, maxsplit=1)]
            # 模型有時照格式把真的內容也包在括號裡「（我）｜（填好報名表）」：拆掉括號；裡面是格式字（人名、要做的事…）的照樣擋
            parts = [p[1:-1].strip() if re.fullmatch(r"[（(][^（()）]+[）)]", p) and not TEMPLATE.search(p[1:-1]) else p for p in parts]
            while len(parts) < 3:
                parts.append("未定")
            out.append({"kind": kind, "person": parts[0], "text": parts[1], "when": parts[2], "lines": cites})
    return out


def best_sentence(text, rows, lines):
    """那幾行裡跟這條字最像的一句（含前後一句）。"""
    best, score = "", -1.0
    for i in lines:
        sents = _sentences(rows[i - 1]["text"])
        for j in range(len(sents)):
            sc = overlap(text, sents[j])
            if sc > score:
                best, score = "".join(sents[max(0, j - 1):j + 2]), sc
    return best


def check_item(item, rows):
    """程式核對：行號存在（沒寫就找字最像的一行）、那一句有講定或接下的說法、不是範例或空話、字對得上、沒有那幾行沒有的數字英文。"""
    text = item["text"]
    lines = [i for i in item["lines"] if 1 <= i <= len(rows)]
    if not lines and rows:
        best = max(range(len(rows)), key=lambda i: overlap(text, rows[i]["text"]))
        if overlap(text, rows[best]["text"]) >= 0.3:
            lines = [best + 1]
    if not lines:
        return False, "沒有行號"
    item["lines"] = lines
    item["sentence"] = best_sentence(text, rows, lines)
    if not (DEC_CUE if item["kind"] == "decision" else ACT_CUE).search(item["sentence"]):
        return False, "那一句沒有講定或接下的說法"
    if GENERIC_TASK.match(text.strip()) or len(text) < 3 or TEMPLATE.search(text) or TEMPLATE.search(item.get("person") or "x"):
        return False, "太空泛或是照抄範例"
    src = "".join(rows[i - 1]["text"] for i in lines)
    if overlap(text, src) < 0.2:
        return False, "跟逐字稿那幾行對不上"
    if meeting.ungrounded(text, src):
        return False, "那幾行沒有的數字或英文"
    return True, "ok"


def verify_prompt(kind, sentence):
    if kind == "decision":
        q = "這段話裡，是不是有人把一件事講定了（拍板、或大家同意就這樣做）？只是提出看法、建議、舉例、提問都算「否」。只回答「是」或「否」。"
    else:
        q = "這段話裡，是不是有人答應自己要去做一件具體的事，或明確請某個人去做一件具體的事？只是說希望、看法、舉例、回憶過去都算「否」。只回答「是」或「否」。"
    return q + "\n\n【這段話】\n" + sentence


def owner_prompt(speaker, task, sentence):
    return (f"下面這段話是「{speaker}」說的。這段話裡，要去做「{task}」的人是誰？"
            f"如果是說話的人自己要做，就回答「{speaker}」；如果是請對方、請大家或別人去做，回答那個人的名字，不知道名字就回答「對方」；"
            "看不出來就回答「不明」。只回答一個詞。\n\n【這段話】\n" + sentence)


def person_ok(person, names, text):
    p = (person or "").strip()
    if not p or p in NO_PERSON or p.startswith(("說話者", "說話人")):
        return False
    if p.casefold() in {n.casefold() for n in names}:
        return True
    return len(p) >= 2 and p.casefold() in (text or "").casefold()


CALLED = re.compile(r"(?:^|[，。,！!？?、\s])([\u4e00-\u9fff]{2,3})你")


def _called(item, names, speaker):
    """「阿哲你下週五前…」這種直接點名：模型找的時候寫的人、或句子裡緊接著「你」的那個名字。找不到回空字串。"""
    sentence = item.get("sentence") or ""
    cands = [(item.get("person") or "").strip()] + [c for c in CALLED.findall(sentence)
                                                     if not NOT_NAME.search(c) or c in names]
    for cand in cands:
        if cand and cand != speaker and cand not in SELF_WORDS and _named(cand, names, sentence):
            return cand
    return ""


def _named(person, names, sentence):
    """要做的人是點名的那個：記錄上有這個名字，或句子裡真的在叫他（「阿哲你…」「阿哲，…」）。
    只是句子裡出現的詞不算（真實場次：一個普通的詞被當成人名）。"""
    if not person_ok(person, names, sentence):
        return False
    p = person.strip()
    if p.casefold() in {n.casefold() for n in names}:
        return True
    return bool(re.search(r"(?:^|[，。,！!？?、\s])" + re.escape(p) + r"(?:你|[，,]\s*你)", sentence or "")) and not NOT_NAME.search(p)


# 「其實你」「好那你」「所以你」：緊接在「你」前面但不是名字的常見字
NOT_NAME = re.compile(r"[每次個些其那所如因但然就還可不這等謝好對沒我他她們的了嗎呢吧啊喔欸嗯是要會想跟和給讓請說看先再也都很]|今天|明天|現在")


SELF_WORDS = ("我", "自己", "我自己", "說話的人", "說話者", "本人")


def block_commitments(rows, names, model):
    """一塊逐字稿裡的說定與接下：模型找、程式核對、模型再看那一句、問要做的人是誰。回傳 (留下的, 丟掉的數目)。"""
    if not rows:
        return [], {"said": 0, "todo": 0}
    found = parse_extract(model(extract_prompt(rows), 300))
    keep, dropped = [], {"said": 0, "todo": 0}
    for it in found:
        ok, _ = check_item(it, rows)
        if ok and not (it["kind"] == "decision" and STRONG_DEC.search(it["sentence"])):
            ok = model(verify_prompt(it["kind"], it["sentence"]), 4).startswith("是")
        if ok and it["kind"] == "action":
            row = rows[it["lines"][0] - 1]
            speaker = row["who"] or "說話的人"
            raw = model(owner_prompt(speaker, it["text"], it["sentence"]), 10)
            owner = raw.splitlines()[0].strip(" 。「」") if raw else "不明"
            if owner == speaker or owner in SELF_WORDS:   # 模型常回「我」「自己」：就是說話的人
                it["who"] = {"line_speaker": True}
            elif owner != speaker and _named(owner, names, it["sentence"]):
                it["who"] = {"name": owner}
            elif owner in ("對方", "你", "他", "她") and _called(it, names, speaker):
                it["who"] = {"name": _called(it, names, speaker)}   # 模型只回「對方」：用句子裡點到的名字
            else:
                ok = False
        if ok:
            keep.append({k: it[k] for k in ("kind", "text", "lines", "sentence") if k in it} | ({"who": it["who"]} if "who" in it else {}))
        else:
            dropped["said" if it["kind"] == "decision" else "todo"] += 1
    return keep, dropped


def conditional(task, sentence):
    """「如果…就…」這種條件句不算答應；但「我明天就可以給你」（自己、講了時間、就可以）是答應。"""
    clauses = [c for c in re.split(r"[，。,；;！？?!]", sentence or "") if c.strip()]
    if not clauses:
        return False
    best = max(range(len(clauses)), key=lambda i: overlap(task, clauses[i]))
    here = clauses[best]
    before = best > 0 and COND_BEFORE.search(clauses[best - 1])
    if not before and "就可以" in here and "我" in here and TIME_WORD.search(here) and not IF_WORD.search(here):
        return False
    return bool(COND.search(here) or before)


def cue_of(kind):
    return DEC_CUE if kind == "decision" else ACT_CUE


HEDGE = re.compile(r"可能|也許|或許|大概|說不定|好像")
ASKING = re.compile(r"多少|什麼|怎麼|哪[裡個些天一]|嗎|呢|？|\?")
TO_ME = re.compile(r"[幫給跟讓替叫請找教]我")
TO_ALL = re.compile(r"大家|你們|各位|同學")


def quote_ok(item, quote):
    """畫面上顯示的那一句本身要站得住（2026-11-29 真實場次：講定的說法在隔壁句、講課時叫聽眾按按鈕、
    舉例時的問句、帶「可能」的猜測，都被當成說定或答應）：
    那一句自己要有講定或接下的說法、不是猜測也不是問句；自己答應的要有「我」（「幫我、給我」這種是請別人，不算），
    而且不是對大家講的；點名別人的要有那個名字或「你」。"""
    if item["kind"] == "decision":
        return (bool(DEC_CUE.search(quote) or STRONG_DEC.search(quote)) and not HEDGE.search(quote) and not ASKING.search(quote)
                and "聽起來" not in quote)
    if not (ACT_CUE.search(quote) or TIME_WORD.search(quote)) or ASKING.search(quote) or HEDGE.search(quote):
        return False
    who = item.get("who") or {}
    if who.get("line_speaker"):
        return "我" in TO_ME.sub("", quote) and not TO_ALL.search(quote)
    name = who.get("name") or ""
    return bool(name and name in quote) or "你" in quote


def locate(item, row, segments):
    """這一條在逐字稿的哪一句（transcript.segments 的第幾句）、原字是哪一段。對不到回 None。
    同一段裡有講定或接下說法的那一句優先。"""
    pool = [i for i, s in enumerate(segments)
            if isinstance(s, dict) and not s.get("failed") and isinstance(s.get("text"), str) and s.get("source") == row.get("source")
            and s["start"] >= row["start"] - 0.05 and s["end"] <= row["end"] + 0.05]
    if not pool:
        pool = [i for i, s in enumerate(segments)
                if isinstance(s, dict) and not s.get("failed") and isinstance(s.get("text"), str)
                and s["start"] < row["end"] and s["end"] > row["start"]]
    best, score = None, -1.0
    for i in pool:
        text = segments[i]["text"]
        sents = _sentences(text) or [text]
        for j, s in enumerate(sents):
            sc = overlap(item["text"], s) + overlap(s, item.get("sentence") or "") + (1.0 if cue_of(item["kind"]).search(s) else 0.0)
            if sc > score:
                best, score = (i, sents, j), sc
    if best is None:
        return None
    i, sents, j = best
    quote = sents[j].strip()
    if len(quote) < 8 and j + 1 < len(sents):
        quote = (sents[j] + sents[j + 1]).strip()
    if not quote or quote not in segments[i]["text"]:
        quote = segments[i]["text"].strip()
    return i, quote


# ---------------------------------------------------------------- 程式直接認的說定與接下（0.9.19 第三輪）
# 4B 模型一塊常只回一條、或把「我明天就可以給你報價單」當成說定、或乾脆回「無」（2026-11-29 真實多人會議：
# 誰說要做什麼 0 條、同一塊裡的第二次表決掉了）。說法本身夠明確的，程式直接從逐字稿認，不靠模型；
# 一個人從頭講到尾的場次（講課、自己錄）不認，那裡的「我等一下…」是講給聽眾的。

SELF_DO = re.compile(
    r"我(?!們)(?:跟[^，。,；]{1,8}?)?(?:會|就|先|再|自己)?(?:負責|來扛|扛)"
    r"|我(?!們)(?:可能|應該)?(?:可以|會)?(?:再|先|會先)(?:去|來)(?=[一-鿿])(?!就?再?說|就?再?講|問|看看|想|聊聊|介紹|分享)"
    r"|我(?!們)(?:可能|應該)?(?:可以|會)?先跟[^，。,；]{1,10}?(?:對|談|確認|約)"
    r"|(?:^|[，。,；])我來(?!再?說|再?講|看|問|想)"
    r"|(?:我(?!們)|回去)[^，。,；]{0,3}?趕一下"
    r"|(?:我(?!們)|回去)[^，。,；]{0,4}?把[^，。,；]{1,10}?(?:落下來|落出來|弄出來|整理出來|做出來|寫出來|算出來|列出來|補上|補齊|改好|弄好|做好|寫好|整理好)")
SELF_WHEN = re.compile(
    r"我(?!們)[^，。,；？?]{0,4}?(?:今天|明天|後天|下週[一二三四五]?|下禮拜[一二三四五]?|禮拜[一二三四五]|週[一二三四五]|月底)"
    r"[^，。,；？?]{0,3}?(?:給|寄|交|傳|弄|做|處理|整理|準備|回覆|約|送|出|改)")
SOFT = re.compile(r"可能|應該")                       # 「我可能可以先把菜單排好」：要有講到什麼時候才算
EXAMPLE = re.compile(r"比如|譬如|舉例|例如|假設")
AGREED = re.compile(r"有共識|就這麼決定|就這樣決定|就這麼定|就這樣定|這樣定了|定調了|就這樣訂|就這麼訂|就照這樣|就這樣辦")
# 「好，最低就是做五十杯」「同意，那就先試用兩週」：先答應，再把講定的數字或期間說出來
ACK_LED = re.compile(r"^[\s嗯對喔欸啊]{0,2}(?:好|同意|OK|ok|可以|沒問題)[啊啦]?[，,！!。\s]")
# 講定的「就是／就先／那就」後面幾個字內就是數字、份量或時間（「第二個就是…」這種序數不算）
SETTLED_AMT = re.compile(r"(?:就是|就先|那就先?|就照|先試)[^，。,；？?！!]{0,6}?(?<!第)(?:\d|[一二三四五六七八九十百千萬兩半]+\s*(?:杯|週|天|次|萬|元|塊|成|人|月|小時|分鐘|場|份|家|%))"
                         r"|(?:就是|就先|那就先?)[^，。,；？?！!]{0,4}?(?:今天|明天|後天|下週|下禮拜|月底|年底)")
# 「這種課算教育訓練那一類」之後別人說同意：歸哪一類的共識
CATEGORY = re.compile(r"(?:算|歸到|歸在|歸為|列為|列在|當作|當成)[^，。,；]{1,12}?(?:類|那一塊|那邊|這邊|裡面)")
AGREED_WEAK = re.compile(r"聽起來|應該|要先取得|要有|還沒|有沒有|沒有共識|如果")
VOTE_TAG = re.compile(r"[，,]?\s*(?:對不對|好不好|同不同意|大家同意|同意|OK嗎|對吧)\s*[？?]\s*$")
CHECKING = re.compile(r"你的(?:邏輯|意思|想法|講法)|你是說|意思是|你是不是")   # 「你的意思是招牌先借隔壁的，對不對？」是在確認聽懂，不是表決
ACK = re.compile(r"^(?:[嗯對好喔欸啊，,。\s]{0,4})(?:同意|OK|ok|好啊|好啦|沒問題|沒有關係|沒關係|可以啊|可以)")
DISSENT = re.compile(r"不確定|不同意|反對|我是想|不行|我不要|不贊成")
DATE = re.compile(r"\d{1,2}\s*月\s*\d{1,2}\s*[日號]|[一二三四五六七八九十]{1,3}月[一二三四五六七八九十]{1,3}[日號]|月底|年底")
FILLER = re.compile(r"[好對啊嗯喔欸呢吧啦囉嘛那就是這樣我們也大家，,。！!\s]")

# ---- 同一組硬擋：每一條要列出來的（程式認的、模型提的）都要過（0.9.19 第四輪建立，第五輪改成照類別的結構）
# 第四輪是一句一句的詞表：沒列到的說法就漏（上個月、老闆說、沒空、萬一），列到的又誤傷（「週四以前」被當成過去）。
# 第五輪每一類照它的結構認：否定看否定字（常見的非否定詞先拿掉）、過去看「指過去的時間」與完成貌
# （接在日期或未來時間後面的「以前／之前／前」是期限）、條件看封閉的連接詞、轉述看說話動詞前面的主詞是不是我。
JOKE = re.compile(r"開玩笑|開個玩笑|說笑|講好玩|哈哈|XD|xd")
# 說定的玩笑（第六輪改成一類；要做的事那邊驗過了，照舊用上面那份）：開…玩笑、說笑／鬧著玩、
# 句尾補一句「騙你的／唬你的／假的啦／亂講的」收回、笑聲
JOKE_DEC = re.compile(r"開[^，。,；]{0,2}玩笑|玩笑話|說笑|(?:說|講|鬧|逗)(?:著|好)玩|"
                  r"(?:騙|唬|逗|鬧|耍)(?:你|妳|你們|大家|人)(?:的|啦|喔|囉|啊|而已)+|"
                  r"(?:假的|亂講的|亂說的|隨便說說|隨便講講)(?:啦|啊|喔|囉|而已)|哈哈|呵呵|XD|xd|笑死")
QUESTION = re.compile(r"[？?]|嗎|多少|什麼|怎麼|哪[裡個些天一]|為什麼|呢\s*[。！!]?\s*$")
UNSURE = re.compile(r"也許|或許|說不定|好像|聽起來|看情況|視情況|看狀況|不一定|未必|大概")
ESTIMATE = re.compile(r"大概[^，。,；]{0,3}?(?:[一二三四五六七八九十兩半幾]|\d)+\s*(?:天|小時|分鐘|週|禮拜|個月)")   # 「大概兩天可以做完」是估工時
NEG_DEC = re.compile(r"還沒|沒有決定|沒有共識|不確定|再看看|再討論|之後再說|先不決定|還不能|沒有人")
NONCOMMIT = re.compile(r"想一下|想想|考慮|看看|再說|評估一下")   # 「我回去想一下再說」不是答應

# 否定：否定字（不、沒、無、未、別…）出現在要做的那句；先拿掉不是否定的常見詞。寧可誤擋「我不會忘記」。
NEG_CHAR = re.compile(r"[不沒無未別甭勿莫]|非(?!常)")
NOT_NEG = re.compile(r"不錯|不過|不好意思|不然|不只|不僅|不斷|差不多|不少|沒問題|沒關係|無論|不管|不客氣|未來|別人|別的|"
                     r"分別|特別|類別|區別|個別|告別|性別|級別|識別|不久|沒錯|不如|毫無疑問|來不及|對不起")

# 指一個時間點的說法（日期、星期、明天、月底、下班…）：後面接「以前／之前／前」是期限，不是過去
TIME_POINT = (r"(?:今天|明天|後天|大後天|今晚|明早|明晚|這週[一二三四五六日天末]?|下下?週[一二三四五六日天末]?|"
              r"(?:這|下下?)(?:禮拜|星期)[一二三四五六日天]?|(?:週|禮拜|星期)[一二三四五六日天末]|週末|月底|月初|月中|年底|年初|"
              r"下個?月|今年|明年|\d{1,2}\s*[月/]\s*\d{1,2}\s*[日號]?|[一二三四五六七八九十]{1,3}月[一二三四五六七八九十]{1,3}[日號]?|"
              r"\d{1,2}\s*[日號]|(?:\d{1,2}|[一二三四五六七八九十兩]{1,3})\s*點(?:半)?|中午|下班|上班|開會|活動|開幕|出發|截止|這|那|此)")
DEADLINE = re.compile(r"(?:在)?" + TIME_POINT + r"\s*(?:以前|之前|前)")
# 指過去的時間：上／去／前／昨＋時間單位、剛才、早就、當時、之前、以前…；完成貌：已經、…完了、…好了
PAST_TIME = re.compile(r"(?:上|前)(?:一|個|兩|幾|半)?(?:週|禮拜|星期|個?月|次|回|陣子|一陣子|些日子|季|年)|去年|前年|前天|前晚|"
                       r"昨[天晚日早]?|剛剛|剛才|剛(?!好|開始)(?=[寄交給送做弄完打傳發簽講說談問訂買])|稍早|早就|早已|當時|當初|那時候?|"
                       r"那個時候|之前|以前|先前|過去|曾經")
DONE = re.compile(r"已經|已(?=[經完把被在])|(?:完|(?<![說講])好|過|掉|出去|出來|起來|下來|進去)了")
# 條件與假設：連接詞是封閉的一類
COND_WORD = re.compile(r"如果|假如|假設|假使|假若|要是(?<![主還就只重需想不]要是)|若是|(?<![倘假])若(?![干是])|萬一|倘若|倘使|一旦|除非|只要|"
                       r"(?<![說講句些他她你])的話")
# 轉述：說話動詞前面的主詞不是我
HEARSAY = re.compile(r"聽說|據說|聽人家?說|傳說|聽到說")
SPEAK = re.compile(r"(?<![比就實以所再怎來雖話是小演解遊勸聽據傳])說(?![不明好定話服法真實])|(?<![演開])講(?![好定話課義座解究])|"
                   r"表示|交代|提到|提過|通知|轉達|告訴|指示|宣布|答應|回覆說|回說")
LEAD = re.compile(r"^(?:[\s嗯對好喔欸啊那所以然後而且但是可是其實就也都還再先剛]|" + TIME_POINT + r"|以前|之前|前)*")
FIRST = re.compile(r"^(?:我們|咱們|我|自己)")
OWNISH = re.compile(r"^(?:我們?|咱們)(?:[^會就也都再先去來要跟和對可能得把給幫在有是已還剛又才一][^，。,；]{0,3})$")   # 「我們老闆說」：我們＋名詞


def _without_deadlines(q):
    return DEADLINE.sub("〔期限〕", q)


def past(q):
    """講的是過去或已經做完的事。「週四以前」「12 月 20 日以前」「下班前」是期限，先拿掉再看。"""
    q = _without_deadlines(q)
    return bool(PAST_TIME.search(q) or DONE.search(q))


def negated(q):
    return bool(NEG_CHAR.search(NOT_NEG.sub("", q)))


# 說定的否定（第六輪）：跟要做的事同一套否定字，但只看否定字是不是落在「講定」那個詞前面（同一個子句、幾個字內）：
# 「沒有定案」「暫時不決定」「沒有達成共識」「我們不同意就這樣訂」要擋；「沒有意見，那就不賣酒了」講定的內容本身是不做，要放行。
# 先拿掉表示贊成的否定說法（沒意見、沒問題、不反對、沒有人反對、不用再討論）。另外「擱置、暫緩、否決、下次再說」本身就是沒定。
# 第七輪補「表示不接受的動詞」一類（反對、否認、否決、拒絕、推翻、撤回、取消、作廢、駁回、不算數…），同樣看子句與先後：
#   動詞在講定的詞前面（「我反對就這樣決定」）、講定的詞在前而動詞收在子句尾或前面是「被」（「這個決定我們否認」「結論被推翻了」）、
#   表態的動詞自己收在子句尾（「大家都反對」）都算沒定；「決定取消第二場」動詞後面還有東西，是講定的內容，放行。
#   另一個子句明白講定、這個子句的否定後面還接著內容（「大家都同意，不採用舊版，就這樣訂」），否定的是內容，放行。
DEC_WORD = r"(?:決定|定案|定調|拍板|共識|結論|決議|同意|贊成|通過|採用|確定|(?<![一固穩指規設特肯否鎖預約])定|訂)"
DEC_NEG = re.compile(r"(?:" + NEG_CHAR.pattern + r")" + r"[^，。,；;！!？?]{0,8}?" + DEC_WORD)
REJECT_STANCE = r"(?:反對|否認|否決|拒絕|駁回|退回|打槍|推翻|不接受|不認同|不承認|不贊成|不同意)"   # 表態：不接受這個決定
REJECT = r"(?:" + REJECT_STANCE[3:-1] + r"|撤回|收回|取消|作廢|撤銷|喊卡|叫停|不算數|不算了)"
END = r"(?:了|啦|喔|囉|啊|掉|的|而已)*\s*$"
REJ_BEFORE = re.compile(REJECT_STANCE + r"[^，。,；;！!？?]{0,8}?" + DEC_WORD)
REJ_AFTER = re.compile(DEC_WORD + r"[^，。,；;！!？?]*?(?:被[^，。,；;！!？?]{0,4}?" + REJECT + r"|" + REJECT + END + r")")
REJ_ALONE = re.compile(REJECT_STANCE + END)
NOBODY = r"(?:沒有?人|無人|沒有任何人|大家都沒有?)"
DEC_ASSENT = re.compile(NOBODY + r"(?:有)?(?:什麼)?(?:反對|不同意|不贊成|否決|意見|異議)|"
                        r"沒有?(?:什麼)?(?:意見|異議|問題|反對)|不反對|(?:不用|不必|不需要|無須|毋須)再?(?:討論|多說|多講|想了|考慮)")
SHELVE = re.compile(r"擱置|暫緩|否決|下次再|改天再|之後再說|再說吧|還在討論")   # 「維持現狀」「先保留」常常就是講定的內容，不算
PARTICLES = re.compile(r"^(?:了|啦|喔|囉|啊|的|而已|下來|下去)*\s*$")


def _dec_clause_neg(c):
    """這個子句講的是沒定（回傳 "rej"／"neg"）或沒有（None）；"content" 表示否定字落在講定的詞前、但那個詞後面還接著內容。"""
    if REJ_BEFORE.search(c) or REJ_AFTER.search(c) or REJ_ALONE.search(c):
        return "rej"
    m = DEC_NEG.search(c)
    if m:
        return "content" if not PARTICLES.match(c[m.end():]) else "neg"
    return None


def dec_negated(q):
    q = NOT_NEG.sub("", DEC_ASSENT.sub("", q))
    if NEG_DEC.search(q) or SHELVE.search(q):
        return True
    marks = [_dec_clause_neg(c) for c in _clauses(q)]
    affirmed = any(m is None and re.search(DEC_WORD, c) for m, c in zip(marks, _clauses(q)))
    return any(m in ("rej", "neg") or (m == "content" and not affirmed) for m in marks)


def conditional_words(q):
    return bool(COND_WORD.search(q))


def reported(q):
    """轉述別人：聽說、據說；或說話動詞（說、表示、講、交代、提到、通知…）前面的主詞不是我／我們，
    而且之後沒有一個由「我／我們」開頭的子句（「設計師說十六像素剛好，我們就採用這個」是自己定的）。"""
    if HEARSAY.search(q):
        return True
    clauses = _clauses(q)
    for n, c in enumerate(clauses):
        for m in SPEAK.finditer(c):
            subject = LEAD.sub("", c[:m.start()])
            subject = re.sub(r"[跟對和給]我們?|告訴我們?|[跟對和給]你們?", "", subject) if not FIRST.match(subject) else subject
            if not subject:
                continue   # 「說好了」「說真的」這種沒有主詞的不算
            if FIRST.match(subject) and not OWNISH.match(re.sub(TIME_POINT, "", subject)):
                continue   # 我說、我跟老闆講：自己說的
            if any(FIRST.match(LEAD.sub("", later)) for later in clauses[n + 1:]):
                continue
            return True
    return False


def blocked(kind, quote, when=""):
    """畫面上要顯示的那一句，碰到下面任何一類就不列（回傳原因，沒碰到回 None）。
    兩種都擋：玩笑、問句、轉述別人、不確定、條件或假設。
    說定另外擋：還沒定、講過去的決定、帶「可能／應該」。
    要做的另外擋：否定、已經做完或講過去、對大家講、只是「想一下再說」、舉例（比如說）；帶「可能／應該」要有前一句講了什麼時候（when）。
    「然後呢，」這種句中的口頭語不算問句。"""
    q = (quote or "").strip()
    if JOKE.search(q) or (kind == "decision" and JOKE_DEC.search(q)):
        return "玩笑"
    if QUESTION.search(re.sub(r"然後呢[，,]|那呢[，,]", "", q)):
        return "問句"
    if reported(q):
        return "轉述別人"
    if UNSURE.search(ESTIMATE.sub("", q)):
        return "不確定"
    if conditional_words(q):
        return "條件或假設"
    if kind == "decision":
        if dec_negated(q):
            return "還沒定"
        if PAST_TIME.search(_without_deadlines(q)) or re.search(r"已經[^，。,；]{0,6}?了", q):   # 「已經確定的事，第一個…」是開場白
            return "講過去的決定"
        if SOFT.search(q):
            return "不確定"
        return None
    if negated(q):
        return "否定"
    if past(q):
        return "已經做完或講過去"
    if TO_ALL.search(q):
        return "對聽眾講"
    if NONCOMMIT.search(q):
        return "不是答應"
    if EXAMPLE.search(q):
        return "舉例"
    if SOFT.search(q) and not when:
        return "不確定"
    return None


# 模型提的「要做的事」還要有正面的結構才列（第五輪）：第一人稱加上要去做的動作；點名某人負責（帶時間）；
# 或前面別人點名請他做、這一句答應接下。只有模型說「是」、句子裡找不到這種結構的，不列。
SELF_SUBJECT = re.compile(r"我們|咱們|我(?!們)")
DO_VERB = re.compile(r"會|來|去|要|負責|扛|把|先|再|可以|處理|準備|整理|寄|交|給|弄|做|問|打|聯絡|確認|安排|趕|改|寫|排|訂|買|找|送|"
                     r"傳|約|帶|查|研究|跟進|追|更新|部署|上線|放|丟|分配|搞定")
NOT_DO = re.compile(r"覺得|認為|猜|想|希望|看|知道|記得|聽|是|有")
REQUEST = re.compile(r"負責|麻煩|幫忙|幫我|可以嗎|來弄|處理|交給")


def structured(item, quote, segments=None, i=None):
    """模型提的「要做的事」句子裡有沒有接下的結構。"""
    q = TO_ME.sub("", quote or "")
    for m in SELF_SUBJECT.finditer(q):
        rest = re.split(r"[，。,；;！!？?]", q[m.end():], maxsplit=1)[0][:8]
        v = DO_VERB.search(rest)
        if v and not NOT_DO.search(rest[:v.start()]):
            return True
    who = item.get("who") or {}
    name = who.get("name") or ""
    if (name and name in quote or "你" in quote) and re.search(r"負責|扛|交給", quote) and TIME_WORD.search(quote):
        return True
    if segments is not None and i is not None and ACK.search((quote or "").strip()):
        me = segments[i].get("speaker")
        for k in range(max(0, i - 2), i):
            s = segments[k]
            if isinstance(s, dict) and s.get("speaker") != me and REQUEST.search(s.get("text") or "") and \
                    re.search(r"你|" + re.escape(name or "\u0000"), s.get("text") or ""):
                return True
    return False


def talk_like(segments):
    """一個人從頭講到尾（講得最多的人佔九成時間以上）。說話人分得出來的場次才看得準；
    process["people"]["looks_like_talk"] 舊場次沒有、兩個人（講者加一句提問）時是 False，所以自己算。"""
    spans = {}
    for s in segments or []:
        if isinstance(s, dict) and not s.get("failed") and isinstance(s.get("text"), str):
            key = s.get("speaker") or s.get("source") or ""
            spans[key] = spans.get(key, 0.0) + max(0.0, float(s.get("end") or 0) - float(s.get("start") or 0))
    total = sum(spans.values())
    return total <= 0 or max(spans.values()) / total >= 0.9


def _clauses(text):
    return [c for c in re.split(r"[，。,；;！!？?]", text or "") if c.strip()]


def _sentence_of(text, pos):
    """text 裡第 pos 個字所在的那一句（含句尾標點），與它在這一段是第幾句。"""
    sents = _sentences(text) or [text]
    at = 0
    for j, s in enumerate(sents):
        if at <= pos < at + len(s):
            return s, j, sents
        at += len(s)
    return sents[-1], len(sents) - 1, sents


def _anchored(segments, i, sent_index, sents):
    """前一句（同一段），或同一個人的上一段講了什麼時候：回傳那幾個時間字，沒有回空字串。"""
    prev = sents[sent_index - 1] if sent_index > 0 else ""
    if not prev and i > 0 and isinstance(segments[i - 1], dict) and segments[i - 1].get("speaker") == segments[i].get("speaker"):
        prev = segments[i - 1].get("text") or ""
    if conditional_words(prev) or QUESTION.search(prev):   # 「明天如果有時間…」：有條件的時間不算講定什麼時候
        return ""
    return "、".join(dict.fromkeys(TIME_WORD.findall(prev)))


def _self_commit(segments, i, names, talk=False):
    """這一句是不是說話的人自己接下一件事（或點名一個記錄上有的名字負責）。回傳 (quote, who, when, 時間在前一句) 或 None。
    一個人講的場次只認「我＋什麼時候＋交出什麼」（「我明天就可以給你報價單」）：講課時的「我來開個…」「我再來…」是講給聽眾的。
    這裡只挑候選；最後列不列由 blocked() 決定（跟模型提的同一組硬擋）。"""
    text = segments[i]["text"]
    for c in _clauses(text):
        m = SELF_WHEN.search(c) if talk else (SELF_DO.search(c) or SELF_WHEN.search(c))
        named = None
        if not m and talk:
            continue
        if not m:
            for name in names:
                if re.search(re.escape(name) + r"\s*(?:來|會|自己)?(?:負責|扛)", c):
                    named = name
                    break
            if not named:
                continue
        elif re.search(r"你|他|她", c[:m.start()]):   # 「你回去把比例落下來」：做的人不是說話的人
            continue
        pos = text.find(c)
        sent, j, sents = _sentence_of(text, pos)
        before = _clauses(sent[:max(0, sent.find(c))])
        if before and COND_BEFORE.search(before[-1]):
            continue
        whole = sent.strip()
        # 畫面上的原話從答應的那個子句開始（「場地分兩區，室內那區就是阿哲負責」只留後半），太短就用整句
        tail = sent[sent.find(c):].strip()
        quote = tail if len(whole) > 40 and len(FILLER.sub("", c)) >= 6 else whole
        if len(quote) > 80:   # 很長的一句只留這個子句
            quote = c.strip()
        when = "、".join(dict.fromkeys(TIME_WORD.findall(quote)))
        outside = ""
        if not when:   # 「明天要交。我可能可以先跟阿哲對完」：時間在前一句
            when = outside = _anchored(segments, i, j, sents)
        if blocked("action", whole, outside) or blocked("action", quote, outside):   # 整句一起看（前面的條件、轉述、過去）
            continue
        return quote, ({"name": named} if named else {"line_speaker": True}), when, outside
    return None


def _decided(segments, i):
    """這一段是不是把一件事講定了：講了「有共識」「就這樣定」、表決大家同意、或在講定的當下講了期限。
    回傳 [(seg, quote, 哪一種)]（同一段可以有好幾條）。"""
    text = segments[i]["text"]
    out = []
    nxt = [segments[k] for k in range(i + 1, min(len(segments), i + 4)) if isinstance(segments[k], dict)]
    if contested(segments, i):
        return out
    m = AGREED.search(text)
    if m:
        sent, j, sents = _sentence_of(text, m.start())
        if not AGREED_WEAK.search(sent) and not ASKING.search(sent) and not HEDGE.search(sent):
            body = FILLER.sub("", AGREED.sub("", sent))
            if len(body) >= 6:
                out.append((i, sent.strip(), "agreed"))
            elif j + 1 < len(sents) and not ASKING.search(sents[j + 1]) and len(sents[j + 1].strip()) >= 8:
                out.append((i, sents[j + 1].strip(), "agreed"))
            elif j > 0 and not ASKING.search(sents[j - 1]) and len(FILLER.sub("", sents[j - 1])) >= 6:
                out.append((i, sents[j - 1].strip(), "agreed"))   # 「攤位費就收三百。那我們就這樣訂。」：講定的內容在前一句
            elif j + 1 == len(sents) and nxt and nxt[0].get("speaker") == segments[i].get("speaker"):
                first = (_sentences(nxt[0]["text"]) or [nxt[0]["text"]])[0].strip()
                if len(first) >= 6 and not ASKING.search(first) and not HEDGE.search(first):
                    out.append((i + 1, first, "agreed"))
    # 表決：提議的人問「對不對？」「大家同意？」，接下來兩段有人答「同意」「OK」「沒有關係」
    if VOTE_TAG.search(text) or re.search(r"大家同意|同意？|同意\?", text):
        acks = [s for s in nxt[:2] if ACK.search((s.get("text") or "").strip())]
        sents = _sentences(text) or [text]
        if acks and not any(CHECKING.search(s) for s in sents if VOTE_TAG.search(s)):
            cands = []
            for s in sents:
                core = s
                while VOTE_TAG.search(core):
                    core = VOTE_TAG.sub("", core)
                core = core.strip()
                if len(core) >= 8 and not ASKING.search(core) and not HEDGE.search(core) and core in text:
                    cands.append(core)
            if cands:
                out.append((i, max(cands, key=len), "vote"))
    # 先答應再說出講定的數字或期間：「好，最低就是做五十杯」「同意，那就先試用兩週」
    sents_all = _sentences(text) or [text]
    for j, sent in enumerate(sents_all):
        if not ACK_LED.match(sent.strip() + " "):
            continue
        for later in sents_all[j:j + 3]:   # 「好！就這樣！最少就是五十杯！」：答應之後兩句內講出數字
            body = later.strip()
            if later is sent:
                body = ACK_LED.sub("", body + " ", count=1).strip()
            if SETTLED_AMT.search(body) and len(body) >= 6:
                out.append((i, later.strip(), "ack"))
                break
    # 歸哪一類的共識：講「某某算某一類」，接下來兩段有別人答同意
    others = [s for s in nxt[:2] if s.get("speaker") != segments[i].get("speaker")]
    if any(ACK.search((s.get("text") or "").strip()) for s in others):
        for sent in _sentences(text):
            if CATEGORY.search(sent) and len(sent.strip()) >= 8:
                out.append((i, sent.strip(), "category"))
    # 講定的當下講了期限（「押金就先繳到 12 月 20 日」）
    if out or AGREED.search(text):
        for s in _sentences(text):
            if DATE.search(s) and not ASKING.search(s) and not HEDGE.search(s):
                cs = _clauses(s)
                k = max((n for n, c in enumerate(cs) if IF_WORD.search(c) or "確定的話" in c), default=-1)
                tail = s[s.find(cs[k + 1]):].strip() if k + 1 < len(cs) else ""
                if tail and DATE.search(tail) and len(tail) >= 6 and all(tail != q for _, q, _ in out):
                    out.append((i, tail, "deadline"))
    return [(k, q, how) for k, q, how in out if not blocked("decision", q)]


def contested(segments, i):
    """講定之後兩三段內有別人說「不確定」「我是想…」：當下沒有真的講定（真實場次：說有共識，馬上有人想走另一條）。"""
    me = segments[i].get("speaker")
    return any(isinstance(s, dict) and s.get("speaker") != me and DISSENT.search(s.get("text") or "")
               for s in segments[i + 1:i + 4])


def scan_rules(segments, names, lo, hi, talk=False):
    """逐字稿第 lo～hi-1 句裡，程式直接認得出的說定與接下（不問模型）。talk：一個人講的場次，只認講者自己有時間的答應。"""
    said, todo = [], []
    for i in range(lo, hi):
        s = segments[i]
        if not isinstance(s, dict) or s.get("failed") or not isinstance(s.get("text"), str):
            continue
        if not talk:
            for k, quote, how in _decided(segments, i):
                if not any(e["seg"] == k and e["quote"] == quote for e in said):
                    said.append({"seg": k, "quote": quote, "how": how})
        hit = _self_commit(segments, i, names, talk)
        if hit:
            todo.append({"seg": i, "quote": hit[0], "who": hit[1], "when": hit[2], "outside": hit[3]})
    # 同一件事前一段剛提、後一段又講一次再問同意：前一段的回應就是後一段的提議時，只留後一段
    seen = {e["seg"] for e in said if e["how"] == "vote"}
    said = [e for e in said if e["how"] != "vote" or not any(e["seg"] < k <= e["seg"] + 2 and k in seen
                                                             and ACK.search((segments[k].get("text") or "").strip()) for k in seen)]
    return said, todo


def _explicit(quote):
    """說法有多明確：數字、英文、日期、時間越多越明確；一樣就留先講的那條（後面常是換句話再講一次）。"""
    return len(re.findall(r"[A-Za-z0-9%]+", quote)) + (2 if DATE.search(quote) else 0) + (1 if TIME_WORD.search(quote) else 0)


CUE_WORDS = re.compile(r"有共識|就這麼決定|就這樣決定|就這樣定|就這樣訂|就這麼訂|定調了|那就|決定|這樣|這麼|定|訂|囉|就是|負責|我們|我|會|一起|來|先|再|好|對|嗯|啊|喔|欸|吧|啦|囉|了|的")


def _content(quote):
    """實際內容：拿掉標點、口頭語、講定與接下的說法，剩下的字。"""
    return re.sub(r"[\W_]", "", CUE_WORDS.sub("", quote or ""))


def merge_same(segments, items):
    """同一件事不要列兩次，但吞掉一條真的比重複列一條嚴重（第五輪收緊）：
    只有同一個人（要做的：同一個做的人）、前後三句內、兩句的實際內容幾乎一樣（拿掉口頭語與講定、接下的說法後，
    兩邊的兩字組各有八成五以上在對方裡、數字一模一樣）才併；留說法最明確的那條。"""
    def who_key(e):
        who = e.get("who") or {}
        return who.get("name") or ("line", segments[e["seg"]].get("speaker"))

    def same(a, b):
        if ("who" in a) != ("who" in b) or abs(a["seg"] - b["seg"]) > 3:
            return False
        if "who" in a and who_key(a) != who_key(b):
            return False
        if "who" not in a and segments[a["seg"]].get("speaker") != segments[b["seg"]].get("speaker"):
            return False
        ca, cb = _content(a["quote"]), _content(b["quote"])
        if len(ca) < 2 or len(cb) < 2:
            return ca == cb
        if re.findall(r"\d+", a["quote"]) != re.findall(r"\d+", b["quote"]):
            return False
        return ca == cb or min(overlap(ca, cb), overlap(cb, ca)) >= 0.85

    kept = []
    for e in items:
        twin = next((k for k in kept if same(k, e)), None)
        if twin is None:
            kept.append(e)
            continue
        kept[kept.index(twin)] = e if _explicit(e["quote"]) > _explicit(twin["quote"]) else twin
    return kept


# ---- 上限與超過上限時怎麼修剪（0.9.19 第五輪補）：兩小時以內的會各 7 條、更長的各 12 條；超過時不讓模型挑
LONG_MEETING_S = 2 * 3600
STRENGTH = {"vote": 5, "agreed": 4, "deadline": 3, "category": 3, "ack": 3, "rule": 3, "model": 1}


def list_limit(segments):
    """說定的事、要做的事各最多幾條：照會議長度（第一句開始到最後一句結束）。"""
    times = [(float(s.get("start") or 0), float(s.get("end") or 0)) for s in segments or [] if isinstance(s, dict)]
    span = (max(e for _, e in times) - min(b for b, _ in times)) if times else 0
    return 12 if span > LONG_MEETING_S else 7


def _strength(e):
    """程式認到的型態越強越前面：表決、講了共識、期限與歸類、接下（程式認的）、模型提的；再看說法多明確。"""
    how = e.get("how") or ("rule" if "outside" in e else "model")
    return STRENGTH.get(how, 1), _explicit(e["quote"])


def loosely_same(segments, a, b):
    """只在超過上限要修剪時用的寬判斷：不管誰講，前後 60 句內講的數字一模一樣；或前後 5 句內實際內容有一半以上一樣。"""
    gap = abs(a["seg"] - b["seg"])
    nums_a, nums_b = re.findall(r"\d+", a["quote"]), re.findall(r"\d+", b["quote"])
    if nums_a and sorted(nums_a) == sorted(nums_b) and gap <= 60:
        return True
    ca, cb = _content(a["quote"]), _content(b["quote"])
    return gap <= 5 and len(ca) >= 2 and len(cb) >= 2 and min(overlap(ca, cb), overlap(cb, ca)) >= 0.5


def trim_to(segments, items, limit):
    """沒超過上限就原樣回傳（保守合併的結果，兩條都留）。超過時：先用寬判斷去掉重複的（留型態強的那條），
    還是超過就留型態最強、說法最明確的，同分留先講的；回傳照時間排好。
    一次只去一條、到上限就停（第六輪：8 條上限 7，不能因為三條數字一樣就一口氣丟兩條）。"""
    if len(items) <= limit:
        return items
    kept = sorted(range(len(items)), key=lambda n: (-_strength(items[n])[0], -_strength(items[n])[1], items[n]["start"]))
    while len(kept) > limit:
        # 從最弱的往回找：有一條更強的還留著、跟它寬判斷算同一件的，先丟這一條；都沒有就丟最弱的
        drop = next((p for p in range(len(kept) - 1, 0, -1)
                     if any(loosely_same(segments, items[kept[p]], items[kept[k]]) for k in range(p))), len(kept) - 1)
        del kept[drop]
    return [items[n] for n in sorted(kept, key=lambda n: items[n]["start"])]


def _key(*parts):
    return hashlib.sha1((PROMPT_VERSION + json.dumps(parts, ensure_ascii=False, sort_keys=True)).encode()).hexdigest()[:16]


class _Cache:
    """這一步的快取寄放在整理重點那一塊的快取檔（summary/block-NNNN.json）裡多一格，不另開檔：
    快取資料夾每塊最多兩份的規矩照舊；那一塊重整過，舊的這幾格跟著留在備用格。那一塊沒有快取檔（整理失敗）就不存。"""

    def __init__(self, cache_dir):
        self.dir = Path(cache_dir) if cache_dir else None

    def _path(self, index):
        return self.dir / f"block-{index:04d}.json" if self.dir is not None else None

    def get(self, index, field, key):
        path = self._path(index)
        doc = meeting.read_json(path) if path is not None and path.is_file() else None
        hit = doc.get(field) if isinstance(doc, dict) else None
        if isinstance(hit, dict) and hit.get("key") == key and "value" in hit:
            return True, hit["value"]
        return False, None

    def put(self, index, field, key, value):
        path = self._path(index)
        doc = meeting.read_json(path) if path is not None and path.is_file() else None
        if isinstance(doc, dict) and doc.get("status") == "ok":
            doc[field] = {"key": key, "value": value}
            meeting.write_json(path, doc)


def _plain(result):
    """整理重點那一塊的結果，拿掉這一步寄放的快取格（算快取鍵用）。"""
    return {k: v for k, v in result.items() if not k.startswith("outline")}


def _pack(vec):
    import base64
    import numpy as np
    return base64.b64encode(np.asarray(vec, dtype=np.float16).tobytes()).decode()


def _unpack(text):
    import base64
    import numpy as np
    return np.frombuffer(base64.b64decode(text), dtype=np.float16).astype(np.float32)


# ---------------------------------------------------------------- 議題分界

def depth_scores(vectors, window=3, reach=6):
    """每個分界點（第 i 塊前面）的深度分數：左右各 window 塊平均向量的相似度，跟左右 reach 塊內最高的相似度比，掉越多越深。"""
    import numpy as np
    e = np.array(vectors, dtype=np.float64)
    n = len(e)
    if n < 2:
        return [0.0] * n
    e = e - e.mean(0)
    norms = np.linalg.norm(e, axis=1, keepdims=True)
    e = e / np.where(norms == 0, 1, norms)

    def sim(i):
        a, c = e[max(0, i - window):i].mean(0), e[i:min(n, i + window)].mean(0)
        d = np.linalg.norm(a) * np.linalg.norm(c)
        return float(a @ c / d) if d else 0.0
    s = [0.0] + [sim(i) for i in range(1, n)]
    depth = [0.0] * n
    for i in range(1, n):
        left = max(s[j] for j in range(max(1, i - reach), i + 1))
        right = max(s[j] for j in range(i, min(n, i + reach + 1)))
        depth[i] = (left - s[i]) + (right - s[i])
    return depth


def lexical_vectors(texts):
    """沒有模型向量時（測試、或取向量失敗）的保底：每塊的兩字組次數。"""
    vocab = {}
    rows = []
    for t in texts:
        counts = {}
        for g in bigrams(t):
            k = vocab.setdefault(g, len(vocab))
            counts[k] = counts.get(k, 0) + 1
        rows.append(counts)
    out = []
    for counts in rows:
        v = [0.0] * max(1, len(vocab))
        for k, c in counts.items():
            v[k] = float(c)
        out.append(v)
    return out


def split_topics(depth, n):
    """深度分數高的地方切開：長的會至少切 lo 段、最多 hi 段；每段至少 MIN_TOPIC_BLOCKS 塊。回傳 [(第一塊, 最後一塊的下一塊)]。"""
    if n < MIN_BLOCKS:
        return [(0, n)]
    lo = max(1, min(6, n // 10))
    hi = max(lo, min(12, n // 4))
    peaks = [i for i in range(1, n) if depth[i] >= depth[i - 1] and (i + 1 >= n or depth[i] >= depth[i + 1])]
    picked = []
    for i in sorted(peaks, key=lambda k: -depth[k]):
        if len(picked) >= hi - 1:
            break
        if depth[i] < DEPTH_MIN and len(picked) >= lo - 1:
            break
        if i >= MIN_TOPIC_BLOCKS and n - i >= MIN_TOPIC_BLOCKS and all(abs(i - j) >= MIN_TOPIC_BLOCKS for j in picked):
            picked.append(i)
    cuts = [0] + sorted(picked) + [n]
    return [(cuts[k], cuts[k + 1]) for k in range(len(cuts) - 1)]


# ---------------------------------------------------------------- 每個議題：標題、重點、還沒談完的

def topic_source(block_results, a, b):
    """議題內的編號清單：舊重點＝「塊.點」、待辦候選＝「塊.a點」。回傳 (給模型的文字, {編號: (字, 時間, 根據)})。"""
    lines, ids = [], {}
    for k in range(a, b):
        r = block_results[k]
        srcs = r.get("point_src") or []
        for j, p in enumerate(r.get("points") or [], 1):
            pid = f"{k + 1}.{j}"
            src = [list(x) for x in (srcs[j - 1] if j - 1 < len(srcs) and srcs[j - 1] else []) if isinstance(x, (list, tuple)) and len(x) == 3]
            ids[pid] = (p, src[0][0] if src else r["start"], src)
            lines.append(f"〔{pid}〕{p}")
        for j, act in enumerate(r.get("actions") or [], 1):
            pid = f"{k + 1}.a{j}"
            ids[pid] = (act, r["start"], [])
            lines.append(f"〔{pid}〕待辦候選：{act}")
    return "\n".join(lines), ids


def split_cites(line):
    cites = []
    for m in CITE.finditer(line):
        cites += re.findall(r"\d+\.a?\d+", next(g for g in m.groups() if g is not None))
    body = CITE.sub("", line).strip(" -•・*").strip()
    if body and not body.endswith(("。", "？", "?", "！", "!")):
        body += "。"
    return body, cites


def point_ok(body, cites, ids, min_overlap=0.2):
    real = [c for c in cites if c in ids]
    if not body or not real:
        return False
    src = "".join(ids[c][0] for c in real)
    if overlap(body, src) < min_overlap or meeting.ungrounded(body, src):
        return False
    return True


def title_points_prompt(src_text):
    return ("以下是會議裡同一段時間的筆記，每行開頭有編號（例如〔12.3〕）。請寫：\n"
            "第一行「標題：」加上這段在談的東西（6 到 15 個字），只寫談的那件事本身，"
            "結尾不要用「議題、策略、規劃、討論、發展、方向」這類什麼都能裝的字。\n"
            "接著 2 到 5 行重點，每行以「- 」開頭，一句話（20 到 50 字），句尾用〔編號〕標出根據哪幾條筆記，例如〔12.3,13.1〕。"
            "誰要做什麼、數字是多少，都要照筆記原本的意思寫，不要改主詞。\n只輸出這些行。\n\n【筆記】\n" + src_text)


def retitle_prompt(src_text, extra=""):
    return (extra + "以下是會議裡同一段時間的筆記。請替這一段取一個標題，6 到 15 個字，只寫在談的那件事本身；"
            "結尾不要用「議題、策略、規劃、討論、發展、方向」這類字。只輸出標題本身。\n\n【筆記】\n" + src_text)


def open_prompt(src_text):
    return ("以下是會議裡同一個議題的筆記，每行開頭有編號。這個議題裡有哪些問題是提出來了、但筆記裡看不到答案或結論的？"
            "最多 2 個，每個一行，以「- 」開頭，寫成一個問句，句尾用〔編號〕標出根據哪幾條筆記。沒有就只回覆「無」。只輸出這些行。\n\n【筆記】\n" + src_text)


def _clean_title(raw):
    line = (raw or "").strip().splitlines()[0] if (raw or "").strip() else ""
    return re.sub(r"^標題\s*[:：]\s*", "", line).strip(" -「」#*").strip()


def make_topic(model, block_results, a, b, dropped):
    src_text, ids = topic_source(block_results, a, b)
    if not ids:
        return {"title": "", "points": []}, []
    raw = model(title_points_prompt(src_text), 450)
    title, pts = "", []
    for line in raw.splitlines():
        line = line.strip()
        if line.startswith("標題"):
            title = _clean_title(line)
        elif line.startswith(("-", "•", "・", "*")):
            pts.append(split_cites(line))
    if not title or VAGUE_END.search(title) or len(title) > 20 or meeting.ungrounded(title, src_text):
        for extra in ("", "標題要像「新人訓練時程」「報價單格式」這樣，直接是那件東西的名字。"):
            t2 = _clean_title(model(retitle_prompt(src_text, extra), 40))
            if t2 and len(t2) <= 20 and not VAGUE_END.search(t2) and not meeting.ungrounded(t2, src_text):
                title = t2
                break
        else:
            if not title or len(title) > 20 or meeting.ungrounded(title, src_text):
                title = ""
    keep = []
    for body, cites in pts:
        ok = point_ok(body, cites, ids)
        real = [c for c in cites if c in ids]
        if ok and all(".a" in c for c in real):
            ok = False
        if ok:
            src = "".join(ids[c][0] for c in real)
            if any(w in body and w not in src for w in OBLIGE):
                ok = False
        if ok and any(overlap(body, k["text"]) >= 0.8 for k in keep):
            ok = False   # 同一點寫了兩次
        if not ok:
            dropped["points"] += 1
            continue
        spans = []
        for c in real:
            for s in ids[c][2]:
                if s not in spans:
                    spans.append(s)
        keep.append({"text": body, "at": round(min(ids[c][1] for c in real), 2), "src": spans})
    if len(keep) > MAX_POINTS:
        dropped["points"] += len(keep) - MAX_POINTS
        keep = keep[:MAX_POINTS]
    if not keep:   # 模型寫的點全部對不上：照時間放這一段的前兩點舊重點（原字）
        olds = [(v[1], v[0], v[2]) for c, v in ids.items() if ".a" not in c]
        keep = [{"text": t, "at": round(at, 2), "src": src} for at, t, src in sorted(olds, key=lambda x: x[0])[:2]]
    keep.sort(key=lambda p: p["at"])
    questions = []
    for line in model(open_prompt(src_text), 200).splitlines():
        if line.strip().startswith(("-", "•", "・", "*")):
            body, cites = split_cites(line.strip())
            body = body.rstrip("。")
            if body.endswith(("？", "?")) and point_ok(body, cites, ids, min_overlap=0.15):
                questions.append({"text": body, "at": round(min(ids[c][1] for c in cites if c in ids), 2)})
            else:
                dropped["open"] += 1
    if len(questions) > 1:
        dropped["open"] += len(questions) - 1
    return {"title": title, "points": keep}, questions[:1]


def pick_prompt(kind, rows):
    listed = "\n".join(f"{i + 1}. {t}" for i, t in enumerate(rows))
    what = {"said": ("一場會議裡說定的事", MAX_SAID), "open": ("一場會議裡還沒有結論的問題", MAX_OPEN)}[kind]
    return f"以下是{what[0]}。請挑出最重要的 {what[1]} 條，只輸出編號，用逗號分開，照原本順序。\n\n{listed}"


def pick(model, kind, texts, limit):
    raw = model(pick_prompt(kind, texts), 40)
    chosen = sorted({int(x) - 1 for x in re.findall(r"\d+", raw) if 0 < int(x) <= len(texts)})[:limit]
    return chosen or list(range(limit))


def overview_prompt(listed, extra=""):
    return ("以下是一場會議依時間順序的段落標題與一點內容。請用 2 到 3 句話（合計 120 字內）說這一場談了哪些事，"
            "要涵蓋前段、中段、後段。只講談了什麼，不寫結論；不要用「決定、確定、最後、定案、結論、共識」這些字。"
            "只能用下面出現的內容，不要條列。" + extra + "\n\n" + listed)


# ---------------------------------------------------------------- 整場

def build(paragraphs, segments, blocks, block_results, sections, action_blocks, display, generate, embed=None, convert=None,
          progress=print, cache_dir=None):
    """整理出 outline。blocks／block_results 是重點整理那一步的塊與每塊的結果；sections 是分好組的舊重點（每一點帶 _block）；
    action_blocks：notes.actions 每一條來自第幾塊。display：說話人編號 → 記錄上的稱呼。
    embed：文字清單 → 向量清單（同一個整理模型的隱藏層）；None 或失敗就用兩字組的保底。回傳 (outline, 統計)。"""
    t0 = time.monotonic()
    model = _Model(generate, convert)
    names = {v for v in display.values() if v and not v.startswith(("說話者", "說話人"))}
    dropped = {"said": 0, "todo": 0, "points": 0, "open": 0}
    n = len(blocks)
    # 1. 每塊找說定與接下（照逐字稿那幾行；結果照塊快取，只重整重點時沒改到的塊不再問模型）
    found = []
    cache = _Cache(cache_dir)
    for k, b in enumerate(blocks):
        rows = block_rows(paragraphs, b, display)
        key = _key("found", sorted(names), [(r["who"], r["text"]) for r in rows])
        hit, value = cache.get(b["index"], "outline_found", key)
        if hit and isinstance(value, dict) and isinstance(value.get("items"), list):
            items, lost = value["items"], value.get("dropped") or {}
        else:
            items, lost = block_commitments(rows, names, model)
            cache.put(b["index"], "outline_found", key, {"items": items, "dropped": lost})
        for part in ("said", "todo"):
            dropped[part] += int(lost.get(part) or 0)
        for it in items:
            row = rows[it["lines"][0] - 1] if rows and 1 <= it["lines"][0] <= len(rows) else None
            if row is not None:
                found.append((k, it, row))
        progress(f"[議題] 第 {k + 1}/{n} 塊：{sum(1 for x in items if x['kind'] == 'decision')} 條說定、"
                 f"{sum(1 for x in items if x['kind'] == 'action')} 條有人接下")
    # 2. 議題分界
    vectors = None
    if n >= MIN_BLOCKS:
        try:
            # 先拿快取：這一塊的字沒變就用上次的向量（沒有模型可取向量時也一樣，切點跟上次一致）
            vectors = [None] * n
            for k, b in enumerate(blocks):
                hit, value = cache.get(b["index"], "outline_vec", _key("vec", b["text"][:EMBED_CHARS]))
                if hit:
                    vectors[k] = _unpack(value)
            todo_k = [k for k in range(n) if vectors[k] is None]
            if todo_k and embed is None:
                vectors = None
            elif todo_k:
                fresh = embed([blocks[k]["text"][:EMBED_CHARS] for k in todo_k])
                for k, vec in zip(todo_k, fresh):
                    packed = _pack(vec)
                    vectors[k] = _unpack(packed)   # 剛算的也用存下來的精度，下次從快取拿到的向量一模一樣、議題切點不會跑掉
                    cache.put(blocks[k]["index"], "outline_vec", _key("vec", blocks[k]["text"][:EMBED_CHARS]), packed)
        except Exception as exc:   # 取不到向量就用保底的分法，不讓這一步失敗
            progress(f"[議題] 取向量沒有做成（{type(exc).__name__}），改用字詞分段")
            vectors = None
    if n >= MIN_BLOCKS and vectors is None:
        vectors = lexical_vectors([b["text"] for b in blocks])
    ranges = split_topics(depth_scores(vectors) if vectors is not None else [0.0] * n, n)
    topic_of = {}
    for t, (a, b) in enumerate(ranges):
        for k in range(a, b):
            topic_of[k] = t
    # 3. 每個議題的標題、重點、還沒談完的
    topics, opens = [], []
    for t, (a, b) in enumerate(ranges):
        # 這一段的舊重點與待辦候選沒變，就用上次寫好的（只重整重點時，沒改到的議題不再問模型）
        key = _key("topic", a, [_plain(r) for r in block_results[a:b]])
        hit, value = cache.get(blocks[a]["index"], "outline_topic", key)
        if hit and isinstance(value, dict) and isinstance(value.get("topic"), dict):
            topic, questions = value["topic"], value.get("questions") or []
            for part, c in (value.get("dropped") or {}).items():
                dropped[part] = dropped.get(part, 0) + int(c or 0)
        else:
            mine = dict.fromkeys(dropped, 0)
            topic, questions = make_topic(model, block_results, a, b, mine)
            for part, c in mine.items():
                dropped[part] += c
            cache.put(blocks[a]["index"], "outline_topic", key, {"topic": topic, "questions": questions, "dropped": mine})
        if not topic["title"]:
            topic["title"] = f"{short_clock(blocks[a]['start'])} 開始的這一段"
        topics.append({"title": topic["title"], "start": round(blocks[a]["start"], 2), "end": round(blocks[b - 1]["end"], 2),
                       "points": topic["points"], "from": {"points": [], "actions": []}})
        opens += [{**q, "topic": t} for q in questions]
        progress(f"[議題] 寫好第 {t + 1} 個議題，共 {len(ranges)} 個（{len(topic['points'])} 點）")
    flat = 0
    for sec in sections:
        for p in sec.get("points") or []:
            k = p.get("_block")
            if isinstance(k, int) and k in topic_of:
                topics[topic_of[k]]["from"]["points"].append(flat)
            flat += 1
    for i, k in enumerate(action_blocks):
        if isinstance(k, int) and k in topic_of:
            topics[topic_of[k]]["from"]["actions"].append(i)
    first = blocks[0]["index"] if blocks else 0

    def picked(kind, texts, limit):
        key = _key("pick", kind, texts)
        hit, value = cache.get(first, f"outline_pick_{kind}", key)
        if hit and isinstance(value, list):
            return value
        value = pick(model, kind, texts, limit)
        cache.put(first, f"outline_pick_{kind}", key, value)
        return value

    if len(opens) > MAX_OPEN:
        chosen = picked("open", [o["text"] for o in opens], MAX_OPEN)
        dropped["open"] += len(opens) - len(chosen)
        opens = [opens[i] for i in chosen]
    # 4. 說定的事、誰說要做什麼：放逐字稿那一句的原字
    said, todo = [], []
    talk = talk_like(segments)

    def block_of(t):
        return next((k for k, b in enumerate(blocks) if b["start"] - 0.05 <= t < b["end"] + 0.05), None)

    # 說法明確的先由程式認；模型找到的同一句不重複列
    r_said, r_todo = scan_rules(segments, names, 0, len(segments), talk)
    for e in r_said:
        seg = segments[e["seg"]]
        k = block_of(seg["start"])
        said.append({"seg": e["seg"], "start": round(seg["start"], 2), "end": round(seg["end"], 2), "source": seg.get("source"),
                     "quote": e["quote"], "topic": topic_of.get(k, 0), "how": e["how"]})
    for e in r_todo:
        seg = segments[e["seg"]]
        k = block_of(seg["start"])
        todo.append({"seg": e["seg"], "start": round(seg["start"], 2), "end": round(seg["end"], 2), "source": seg.get("source"),
                     "quote": e["quote"], "who": e["who"], **({"when": e["when"]} if e["when"] else {}), "done": False,
                     "topic": topic_of.get(k, 0), "outside": e["outside"]})
    for k, it, row in found:
        where = locate(it, row, segments)
        if where is None:
            dropped["said" if it["kind"] == "decision" else "todo"] += 1
            continue
        i, quote = where
        if not quote_ok(it, quote) or blocked(it["kind"], quote) or \
                (it["kind"] == "action" and not structured(it, quote, segments, i)):   # 模型提的也過同一組硬擋，要做的還要有接下的結構
            dropped["said" if it["kind"] == "decision" else "todo"] += 1
            continue
        seg = segments[i]
        entry = {"seg": i, "start": round(seg["start"], 2), "end": round(seg["end"], 2), "source": seg.get("source"), "quote": quote}
        if it["kind"] == "decision":
            if any(e["seg"] == i or overlap(quote, e["quote"]) >= 0.6 for e in said):
                continue
            if contested(segments, i):
                dropped["said"] += 1
                continue
            said.append({**entry, "topic": topic_of.get(k, 0), "how": "model"})
        else:
            if conditional(it["text"], it["sentence"]):
                dropped["todo"] += 1
                continue
            when = "、".join(dict.fromkeys(TIME_WORD.findall(it["sentence"])))
            if any(e["seg"] == i or overlap(quote, e["quote"]) >= 0.6 for e in todo):
                continue
            todo.append({**entry, "who": it["who"], **({"when": when} if when else {}), "done": False, "topic": topic_of.get(k, 0)})
    # 每一條最後再過一次同一組硬擋（程式認的在挑的時候過了，這裡是保險），再把同一件事併成一條
    for part, items, kind in (("said", said, "decision"), ("todo", todo, "action")):
        keep = [e for e in items if not blocked(kind, e["quote"], e.get("outside", ""))]
        dropped[part] += len(items) - len(keep)
        items[:] = keep
    limit = list_limit(segments)
    for part, items in (("said", said), ("todo", todo)):
        items.sort(key=lambda e: e["start"])
        merged = trim_to(segments, merge_same(segments, items), limit)
        dropped[part] += len(items) - len(merged)
        items[:] = [{k: v for k, v in e.items() if k not in ("how", "outside")} for e in merged]
    said.sort(key=lambda e: e["start"])
    todo.sort(key=lambda e: e["start"])
    said = [{"id": f"said-{j + 1}", **e} for j, e in enumerate(said)]
    todo = [{"id": f"todo-{j + 1}", **e} for j, e in enumerate(todo)]
    # 5. 概述：只講談了什麼
    listed = "\n".join(f"{t + 1}. {tp['title']}：" + (tp["points"][0]["text"] if tp["points"] else "") for t, tp in enumerate(topics))
    key = _key("overview", listed)
    hit, value = cache.get(first, "outline_overview", key)
    if hit and isinstance(value, list) and len(value) == 2:
        overview, how = value
    else:
        overview, how = "", "model"
        for extra in ("", "再提醒一次：只寫談了什麼。"):
            overview = model(overview_prompt(listed, extra), 250).strip()
            if overview and not CONCLUDE.search(overview) and not meeting.ungrounded(overview, listed):
                break
        else:
            overview, how = "這一場談了：" + "、".join(tp["title"] for tp in topics) + "。", "titles_only"
        cache.put(first, "outline_overview", key, [overview, how])
    outline = {"version": VERSION, "ok": True, "overview": overview, "overview_how": how, "said": said, "todo": todo,
               "topics": topics, "open": opens, "removed": []}
    stats = {"ok": True, "blocks": n, "topics": len(topics), "said": len(said), "todo": len(todo), "open": len(opens),
             "calls": model.calls, "seconds": round(time.monotonic() - t0, 1), "dropped": dropped}
    return outline, stats


def failed(exc, why=None):
    """這一步做不成時 notes.json 與 process.json 寫的那一句。"""
    why = why or ("模型沒有回應" if isinstance(exc, (RuntimeError, TimeoutError, MemoryError)) else "整理的程式出了問題")
    text = f"整理說定的事與議題時沒有做完（{why}）；重點照舊版的樣子顯示，可以按「重新整理重點」再試"
    return {"version": VERSION, "ok": False, "why": text}, {"ok": False, "failed": text.split("，可以按")[0]}


def mark_md_failed(folder, notes, exc):
    """寫 md 時新骨架出錯：notes.json 的 outline 記成沒做成、process.json 的 outline 跟著記（這兩個檔在的話），不丟例外。"""
    bad, stats = failed(exc, "寫會議記錄檔時出錯")
    stats.update(error=type(exc).__name__, where="md")
    notes["outline"] = bad
    folder = Path(folder)
    with contextlib.suppress(Exception):
        if (folder / "notes.json").is_file():
            meeting.write_json(folder / "notes.json", notes)
    with contextlib.suppress(Exception):
        proc = meeting.read_json(folder / "process.json") if (folder / "process.json").is_file() else None
        if isinstance(proc, dict):
            proc["outline"] = stats
            meeting.write_json(folder / "process.json", proc)


def sync_process(notes, process):
    """整理過程中寫 md 時這一步被記成沒做成：記憶體裡的 process 也跟著改（之後整份寫回去時不會蓋掉）。"""
    o = notes.get("outline") if isinstance(notes, dict) else None
    if isinstance(o, dict) and o.get("ok") is False and isinstance(process.get("outline"), dict) and process["outline"].get("ok"):
        process["outline"] = {"ok": False, "failed": o.get("why", "").split("，可以按")[0], "where": "md"}


def run_step(folder, paragraphs, segments, keep, display, generate, embed, convert, progress, process):
    """會後整理與只重整重點共用：跑這一步、寫進 process["outline"]，回傳要放進 notes.json 的 outline。不會丟例外。"""
    try:
        outline, stats = build(paragraphs, segments, keep["blocks"], keep["results"], keep["sections"], keep["action_blocks"],
                               display, generate, embed=embed, convert=convert, progress=progress,
                               cache_dir=Path(folder) / "summary")
    except Exception as exc:
        outline, stats = failed(exc)
        stats["error"] = type(exc).__name__   # 只記錯的種類：訊息裡可能有逐字稿的字
        progress(f"[議題] {stats['failed']}（{stats['error']}）")
    process["outline"] = stats
    return outline


# ---------------------------------------------------------------- notes.json 上的 outline：讀、同步、帶過去

def get(notes):
    """notes.json 裡做成的 outline（ok:true 而且形狀對）；沒有或做不成回 None。"""
    o = notes.get("outline") if isinstance(notes, dict) else None
    if not isinstance(o, dict) or o.get("ok") is not True:
        return None
    for part in ("said", "todo", "topics", "open", "removed"):
        if not isinstance(o.get(part), list):
            o[part] = []
    o["said"] = [e for e in o["said"] if isinstance(e, dict) and isinstance(e.get("quote"), str)]
    o["todo"] = [e for e in o["todo"] if isinstance(e, dict) and isinstance(e.get("quote"), str)]
    o["topics"] = [t for t in o["topics"] if isinstance(t, dict) and isinstance(t.get("title"), str)]
    o["open"] = [q for q in o["open"] if isinstance(q, dict) and isinstance(q.get("text"), str)]
    if not isinstance(o.get("overview"), str):
        o["overview"] = ""
    return o


def status(folder, notes):
    """speakers 最外層的 outline_status：ok／old（舊版整理的）／failed／talk（一個人講）／none（還沒整理或只有你記的）。"""
    kind = meeting.session_kind(folder)
    if kind != "processed" or not isinstance(notes, dict):
        return {"state": "none", "why": None}
    info = meeting.read_json(Path(folder) / "session.json", {}) or {}
    if isinstance(info, dict) and info.get("kind") == "talk":
        return {"state": "talk", "why": None}
    o = notes.get("outline")
    if isinstance(o, dict):
        if o.get("ok") is True:
            return {"state": "ok", "why": None}
        return {"state": "failed", "why": o.get("why") if isinstance(o.get("why"), str) else failed(Exception())[0]["why"]}
    if notes.get("ok") and not notes.get("only_user_notes"):
        return {"state": "old", "why": "這場的重點是舊版整理的"}
    return {"state": "none", "why": None}


def note_texts(notes):
    """整場取代會改的模型字：(部位, 編號, 位置鍵, 字, 議題標題)。說定與要做的 quote 是逐字稿的字，跟著那一句換，不列在這裡。"""
    o = get(notes)
    if o is None:
        return []
    out = []
    if o["overview"]:
        out.append(("overview", 0, None, o["overview"], None))
    flat = 0
    for t, tp in enumerate(o["topics"]):
        out.append(("topic", t, t, tp["title"], None))
        for j, p in enumerate(tp.get("points") or []):
            if isinstance(p, dict) and isinstance(p.get("text"), str):
                out.append(("points", flat, (t, j), p["text"], tp["title"]))
            flat += 1
    for q, row in enumerate(o["open"]):
        out.append(("open", q, q, row["text"], None))
    return out


def text_at(notes, part, key):
    o = get(notes)
    if part == "overview":
        return o["overview"]
    if part == "topic":
        return o["topics"][key]["title"]
    if part == "points":
        return o["topics"][key[0]]["points"][key[1]]["text"]
    return o["open"][key]["text"]


def set_text(notes, part, key, text):
    o = notes["outline"]
    if part == "overview":
        o["overview"] = text
    elif part == "topic":
        o["topics"][key]["title"] = text
    elif part == "points":
        o["topics"][key[0]]["points"][key[1]]["text"] = text
    else:
        o["open"][key]["text"] = text


def sync_quotes(notes, index, before, after, spans=None, target=None):
    """逐字稿第 index 句從 before 改成 after：說定與要做的 quote 跟著改。
    整場取代（有 spans）：quote 裡被換到的那幾處照樣換；其他改法：quote 還在新的句子裡就不動，不在了就換成整句新的字。
    回傳改了幾條。"""
    o = get(notes)
    if o is None:
        return 0
    changed = 0
    for e in o["said"] + o["todo"]:
        if e.get("seg") != index:
            continue
        quote = e["quote"]
        new = None
        if spans is not None and target is not None:
            at = before.find(quote)
            if at >= 0:
                inside = [(a - at, b - at) for a, b in spans if a >= at and b <= at + len(quote)]
                cross = [1 for a, b in spans if a < at + len(quote) and b > at and not (a >= at and b <= at + len(quote))]
                if not cross:
                    new = quote
                    for a, b in sorted(inside, reverse=True):
                        new = new[:a] + target + new[b:]
        if new is None or new not in after:
            new = quote if quote in after else after.strip()
        if new != quote:
            e["quote"] = new
            changed += 1
    # 改到只剩標點或「嗯。」：那一條已經對不上任何說法，由這裡拿掉（跟著這一次改字的快照，復原時一起回來；不記進 removed，
    # 之後那一句再改字、重新整理時照樣可以再列出來）
    for part in ("said", "todo"):
        o[part] = [e for e in o[part] if e.get("seg") != index or not hollow(e["quote"])]
    return changed


HOLLOW_KEEP = re.compile(r"[\s\W_嗯啊喔欸呃哦噢唉哈對好吧呢啦囉嘛耶]")


def hollow(quote):
    """原話被改到沒有內容：拿掉標點、空白與「嗯、啊、喔、對、好」這類單字口頭語後，剩不到兩個字。"""
    return len(HOLLOW_KEEP.sub("", quote or "")) < 2


def remap_actions(notes, removed):
    """notes.actions 第 removed 條（從 0 數）被拿掉：每個議題 from.actions 跟著改位置。"""
    o = get(notes)
    if o is None:
        return
    for tp in o["topics"]:
        src = tp.get("from") if isinstance(tp.get("from"), dict) else {}
        acts = [i for i in src.get("actions") or [] if isinstance(i, int)]
        src["actions"] = [i - 1 if i > removed else i for i in acts if i != removed]
        tp["from"] = {**src, "points": src.get("points") or []}


def reindex_actions(notes, kept):
    """notes.actions 只留下 kept 這幾條（原本的位置，照順序）：每個議題 from.actions 換成新的位置。"""
    o = get(notes)
    if o is None:
        return
    where = {old: new for new, old in enumerate(kept)}
    for tp in o["topics"]:
        src = tp.get("from") if isinstance(tp.get("from"), dict) else {}
        tp["from"] = {**src, "points": src.get("points") or [],
                      "actions": [where[i] for i in src.get("actions") or [] if isinstance(i, int) and i in where]}


def _same(a, b):
    try:
        return a.get("source") == b.get("source") and a.get("quote") == b.get("quote") and abs(float(a["start"]) - float(b["start"])) < 0.05
    except (KeyError, TypeError, ValueError):
        return False


def carry_over(old, new):
    """重新整理同一場：勾掉的「誰說要做什麼」照樣勾著、拿掉的不再列（同一句：時間、哪條聲音、原字都一樣才算）。"""
    o_old = get(old) if isinstance(old, dict) else None
    o_new = get(new) if isinstance(new, dict) else None
    if o_old is None or o_new is None:
        return
    removed = [r for r in o_old.get("removed") or [] if isinstance(r, dict)]
    if removed:
        for part, kind in (("said", "said"), ("todo", "todo")):
            o_new[part] = [e for e in o_new[part] if not any(r.get("kind") == kind and _same(e, r) for r in removed)]
        o_new["removed"] = removed
    for e in o_new["todo"]:
        if any(x.get("done") is True and _same(e, x) for x in o_old["todo"]):
            e["done"] = True


# ---------------------------------------------------------------- 指令：拿掉一條、勾一條

NOT_FOUND = "outline_item_not_found"
NO_OUTLINE = "no_outline"


def _load(folder):
    import meeting_review
    folder = meeting_review.check_files(folder)
    meeting_review._need_notes(folder)
    notes = meeting.read_json(folder / "notes.json")
    if not isinstance(notes, dict) or not notes:
        raise meeting_review.ReviewError(meeting.cannot_edit(folder))
    o = get(notes)
    if o is None:
        raise meeting_review.ReviewError("這場的重點是舊版整理的，沒有「誰說要做什麼」；重新整理重點之後才有", code=NO_OUTLINE)
    return folder, notes, o


def _find(o, item_id):
    for part in ("said", "todo"):
        for i, e in enumerate(o[part]):
            if e.get("id") == item_id:
                return part, i, e
    return None, None, None


def remove_item(folder, item_id):
    """畫面上拿掉一條說定的事或要做的事：記在 removed（重新整理後同一句不再列），三份 md 跟著重寫；可以 undo。"""
    import meeting_review
    folder, notes, o = _load(folder)
    item_id = (item_id or "").strip()
    part, i, e = _find(o, item_id)
    if part is None:
        raise meeting_review.ReviewError(f"這場沒有「{item_id}」這一條（可能已經拿掉了）", code=NOT_FOUND)
    seen = meeting.read_json(folder / "notes.json")
    with meeting_review._action(folder, "outline_remove"):
        meeting_review._unchanged_since(folder, "notes.json", seen)
        o[part].pop(i)
        o["removed"].append({"kind": part, "start": e.get("start"), "source": e.get("source"), "quote": e.get("quote")})
        meeting.write_json(folder / "notes.json", notes)
        meeting.rerender(folder)
    return {"removed": item_id, "kind": part, "left": len(o[part])}


def check(folder, item_id, done):
    """勾「誰說要做什麼」的一條（done＝True 做完）；一樣的狀態不動、不留快照；可以 undo。"""
    import meeting_review
    folder, notes, o = _load(folder)
    item_id = (item_id or "").strip()
    part, i, e = _find(o, item_id)
    if part == "said":
        raise meeting_review.ReviewError(f"「{item_id}」是說定的事，不能勾；只有「誰說要做什麼」可以勾", code=NOT_FOUND)
    if part is None:
        raise meeting_review.ReviewError(f"這場沒有「{item_id}」這一條（可能已經拿掉了）", code=NOT_FOUND)
    if bool(e.get("done") is True) == bool(done):
        return {"id": item_id, "done": bool(done), "changed": False}
    seen = meeting.read_json(folder / "notes.json")
    with meeting_review._action(folder, "outline_check"):
        meeting_review._unchanged_since(folder, "notes.json", seen)
        e["done"] = bool(done)
        meeting.write_json(folder / "notes.json", notes)
        meeting.rerender(folder)
    return {"id": item_id, "done": bool(done), "changed": True}


# ---------------------------------------------------------------- md

def _speaker_at(paragraphs, start, source, display):
    for p in paragraphs or []:
        if p.get("failed"):
            continue
        if (not source or p.get("source") == source) and p["start"] - 0.05 <= float(start) <= p["end"] + 0.05:
            return display.get(p.get("speaker"))
    return None


def body_lines(outline, paragraphs, display, old_sections, old_actions, failed_blocks, yours):
    """有 outline 的場次，重點.md 與會議記錄.md 的本文（新順序）；舊的每 3.5 分鐘重點放最後。"""
    out = ["## 這一場在談什麼", "", outline["overview"], "", "## 說定的事", ""]
    if outline["said"]:
        for e in outline["said"]:
            who = _speaker_at(paragraphs, e["start"], e.get("source"), display)
            out.append(f"- {short_clock(e['start'])}　" + (f"{who}：" if who else "") + e["quote"])
    else:
        out.append("沒有抓到明確說定的事")
    out += ["", "## 誰說要做什麼", ""]
    if outline["todo"]:
        for e in outline["todo"]:
            who = e.get("who") if isinstance(e.get("who"), dict) else {}
            name = who.get("name") if isinstance(who.get("name"), str) else _speaker_at(paragraphs, e["start"], e.get("source"), display)
            parts = ([name] if name else []) + [e["quote"]] + ([e["when"]] if isinstance(e.get("when"), str) and e["when"] else [])
            out.append(("- [x] " if e.get("done") is True else "- [ ] ") + "｜".join(parts))
    else:
        out.append("沒有抓到明確有人接下的事")
    out += ["", "## 照議題", ""]
    for tp in outline["topics"]:
        out += [f"### {tp['title']}（{short_clock(tp.get('start'))}–{short_clock(tp.get('end'))}）", ""]
        out += [f"- {short_clock(p.get('at'))}　{p['text']}" for p in tp.get("points") or [] if isinstance(p, dict)] + [""]
    if outline["open"]:
        out += ["## 還沒談完的", ""] + [f"- {q['text']}" for q in outline["open"]] + [""]
    if yours:
        out += [f"## {yours['title']}", ""] + [f"- {t}" for t in yours["points"]] + [""]
    out += ["## 原本每 3.5 分鐘的重點", ""]
    for s in old_sections:
        out += [f"### {s['title']}", ""] + [f"- {p['text']}" for p in s["points"]] + [""]
    if failed_blocks:
        spans = "、".join(f"{meeting.clock(b['start'])}–{meeting.clock(b['end'])}" for b in failed_blocks[:8])
        out += [f"有 {len(failed_blocks)} 段沒有整理出重點（{spans}），請看逐字稿。", ""]
    if old_actions:
        out += ["### 當時列出的待辦候選", ""] + [f"- {a}" for a in old_actions] + [""]
    return out
