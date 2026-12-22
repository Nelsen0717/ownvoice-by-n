"""待辦的程式判斷（第一輪 A 修補，2026-11-23）：哪一條是「錄音當下就在做的事」、哪一條真的有說要做什麼、有沒有照原文寫。

模型照提示列待辦時，仍常把「叫對方現在講兩句」「過來一下」這種當場的請求列進來，而且寫法每次不一樣（「要講兩句話」
「叫他來講幾句」「到這邊來講話」）；在提示裡多舉例它會照抄例子、列完再逐條問「是不是會後才做」它一律答「是」（本機 Qwen3-4B
實測）。所以這一種交給程式，但不靠「開頭是哪幾個字」，而是照下面的判準拆句子：

1. 先拿掉前面的虛詞：要、需要、得、請、麻煩、先、再、就、來、去、你、我們、大家、叫某人、讓某人…
2. 剩下的開頭是「說話類」（講、說、聊、談，可帶「陪我／跟我／隨便／再／繼續」）或「移動到這裡」（過來、到這邊來、來這裡…）。
3. 後面只剩泛泛的量（任何數量＋句、句話、下、次、秒、分鐘、點、些、一個笑話…；不再一個一個列舉），沒有說給誰、沒有內容、
   沒有時間 → 當場的事。「每個人／輪流／大家」當主詞、「到前面來／上台」加說話類也一樣。英文補最基本的幾種（Say something、Come over here）。
4. 只要有對象（跟／給／向／對＋人或單位，「跟我」「陪我」這種在場的人不算）、有內容（預算、報價、貨會晚到）、或有時間，就是真的待辦。
5. 出處那一句是當面提的請求問句（…好嗎、可以…嗎、…好不好）而且動作是說話類、沒有對象也沒有時間：也算當場。
6. 說話類後面接的是一個問句（「講等一下要去哪裡」「說說看你喜歡吃什麼」），沒有對象也沒有時間：那是當場的閒聊話題。
"""
import re

HAN = re.compile(r"[一-鿿]")
EN_WORD = re.compile(r"[A-Za-z][A-Za-z0-9'’.-]*")

# 1. 前面的虛詞（一次拿掉一個，直到拿不掉）
LEAD = re.compile(r"^(?:需要|必須|麻煩|可以|記得|要|得|請|先|再|就|也|來|去|你們|妳們|你|妳|您|我們|大家輪流|大家|各位|"
                  r"每一個人|每個人|每一位|每位|每個|每人|輪流|一個一個|一個接一個|"
                  r"(?:叫|讓|請|找)[^，,。！!？?\s]{0,4}?(?=過來|過去|到這|到那|來|講|說|聊|談))\s*")
# 2. 移動到這裡
MOVE = re.compile(r"^(?:過來這邊|過來這裡|過來|到這邊來|到這裡來|到這邊|到這裡|來這邊|來這裡|進來|來一下|"
                  r"到前面來|到前面|到台上來|到台上|上台來|上台|站起來)\s*")
# 2. 說話類（「說明、說服、講解、講好、說定、談判、談妥…」是工作，不是說話本身）
SPEECH = re.compile(r"^(?:陪我|跟我|和我|對我|給我|陪大家|跟大家|陪你|跟你)?\s*(?:隨便|再|繼續|多|先|來)?\s*"
                    r"(?:聊聊|聊天|聊|講講|講話|說說|說話|談談|講|說|談)(?![明服解好定判妥成清])\s*")
# 3. 泛泛的量（拿掉之後什麼都不剩，就是沒有對象、內容、時間）
# 數量（任何數字、幾、兩、半…）＋沒有實質內容的量詞或東西：都算「泛泛的量」，不再一個一個列
QTY = r"(?:\d+|[一二兩三四五六七八九十百幾半]+)"
FILLER = re.compile(r"^(?:" + QTY + r"?\s*個?\s*(?:句話|句|下下|下子|下|次|聲|會兒|笑話|故事|點話|點東西|點|些)|"
                    r"再一次|個?\s*" + QTY + r"\s*個?\s*(?:秒鐘|秒|分鐘|分)|半分鐘|一會|"
                    r"東西|話|看看|看|聽聽|給我聽|給大家聽|聽|"
                    r"隨便|什麼都可以|都可以|就好了|就好|好了|而已|陪我|跟我|吧|啦|嘛|喔|哦|呀|啊|囉|呢|欸|好嗎|好不好|可以嗎|行嗎|嗎|"
                    r"ok|okay|OK|Okay|please|Please|[，,。.！!？?～~、\s])")
# 4. 有對象（在場的「我、大家、你」不算）
TARGET = re.compile(r"(?:跟|給|向|對|和|找|通知|告訴|轉告|回覆|回)\s*(?!我(?!們公司)|大家|你|妳|您|自己)[A-Za-z一-鿿]")
# 4. 有時間
TIME = re.compile(r"明天|後天|今天|今晚|晚上|早上|上午|下午|中午|下週|下周|下禮拜|這週|本週|週[一二三四五六日末]|禮拜[一二三四五六日天]|"
                  r"月底|月初|年底|之前|以前|前[要會給]|之後|以後|回去|下次|下班|會後|晚點|改天|找時間|有空|\d+\s*[號日點]|"
                  r"tomorrow|tonight|next week|by (?:mon|tue|wed|thu|fri|sat|sun)", re.I)
# 5. 當面請求問句
REQUEST_QUESTION = re.compile(r"(?:好嗎|好不好|可以嗎|可不可以|能不能|行不行|好啦|拜託|一下嘛)[^。！!]{0,4}$|[？?]\s*$")
# 6. 問句話題
QUESTION_TOPIC = re.compile(r"哪裡|哪邊|哪個|哪家|什麼|誰|怎麼|怎樣|如何|為什麼|幹嘛|多少|幾點|嗎")


def _strip_lead(text):
    """拿掉前面的虛詞；碰到「移動到這裡」（來這邊、過來）就停，不把「來」當虛詞吃掉。"""
    for _ in range(8):
        if MOVE.match(text):
            break
        m = LEAD.match(text)
        if not m or not text[m.end():]:
            break
        text = text[m.end():]
    return text


def _strip_filler(text):
    for _ in range(40):
        m = FILLER.match(text)
        if not m:
            break
        text = text[m.end():]
    return text


# 英文最基本的幾種：Say something、Come over here、Talk to me、Say a few words…
ENGLISH_SPOT = re.compile(r"^(?:(?:please|can you|could you|just)\s+)*(?:say|talk|speak|come(?:\s+over)?(?:\s+here)?|come here)"
                          r"(?:\s+(?:something|anything|a\s+few\s+words|a\s+word|a\s+little|a\s+bit|for\s+a\s+bit|more|again|"
                          r"over\s+here|here|to\s+me|with\s+me|please|now|ok|okay))*[\s.!?,]*$", re.I)


def spot_reason(body, source_line=""):
    """這條「待辦」是錄音當下就在做的事（說話、過來）的原因；不是就回 None。可以單獨測。"""
    text = (body or "").strip()
    if not text or TIME.search(text):
        return None
    if ENGLISH_SPOT.match(text):
        return "talk_now"
    core = _strip_lead(text)
    moved = MOVE.match(core)
    rest = core[moved.end():] if moved else core
    rest = _strip_lead(rest) if moved else rest   # 「過來再講」「到這邊來講話」
    spoken = SPEECH.match(rest)
    if spoken:
        rest = rest[spoken.end():]
    if not moved and not spoken:
        return None
    if TARGET.search(rest):
        return None
    left = _strip_filler(rest)
    if not left:
        return "talk_now" if spoken else "come_over"
    if spoken and QUESTION_TOPIC.search(left) and not EN_WORD.search(left):
        return "chat_topic"
    if spoken and source_line and REQUEST_QUESTION.search(source_line.strip()):
        return "asked_now"
    return None


def on_the_spot(body, source_line=""):
    return spot_reason(body, source_line) is not None


def source_line(body, block_text):
    """這條待辦最可能出自這一塊的哪一句（共用字最多的那一句，句號問號驚嘆號換行切開）；找不到就回空字串。"""
    best, score = "", 0
    for line in re.split(r"(?<=[。！!？?\n])", block_text or ""):
        n = sum(1 for ch in set(body) if HAN.match(ch) and ch in line)
        if n > score:
            best, score = line.strip(), n
    return best


# 兩個英文字的待辦要「動詞＋受詞」（send report）；第一個字是這些就不像要做的事（thank you、ok sure、the report）
NOT_EN_VERB = {"ok", "okay", "yes", "yeah", "no", "thank", "thanks", "hello", "hi", "hey", "sure", "good", "nice", "great", "cool",
               "the", "a", "an", "i", "you", "we", "he", "she", "it", "they", "my", "your", "our", "me", "this", "that", "so",
               "well", "just", "maybe", "oh", "wow", "bye", "sorry", "please", "test", "testing"}


def has_task(body):
    """有沒有說要做什麼：中文至少 2 個漢字；或英文至少 3 個單字（「Alice：send the report…」）；
    或兩個英文字、第一個像動詞（「send report」，不是「thank you」「ok sure」）。"""
    words = EN_WORD.findall(body or "")
    if len(HAN.findall(body or "")) >= 2 or len(words) >= 3:
        return True
    return len(words) == 2 and words[0].casefold() not in NOT_EN_VERB
