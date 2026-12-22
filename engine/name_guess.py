"""從對話內容推測說話人的名字：本機模型只提名，程式把關，寧可不標、不要標錯。

流程
1. 逐字稿每一段一行，帶行號與說話人代號（說話人 A、B…），交給整理用的同一個本機模型，
   請它列出「哪個代號可能叫什麼、根據哪幾行、是自我介紹還是被別人叫」。
2. 程式不相信模型，每一條都自己重查（check_candidate）：
   - 名字必須真的出現在引用的那幾行。
   - 自我介紹：那一行是這位自己說的，而且是「我是／我叫／叫我…」後面緊接名字、名字後面就斷句。
   - 被稱呼：名字單獨成一句或在句首接「你」（「小美，你覺得呢」「謝謝小美」「你覺得呢，小美？」）。
     被叫的名字屬於聽的人，不是說的人：兩人對話時就是另一位；三人以上要至少兩次「叫了名字、下一個開口的就是他」。
   - 只是提到（「小美說」「跟小美講」）不算；提到不在場（「小美今天沒來」）整個名字都不用。
   - 「老婆、老公、寶貝、老闆…」這類稱謂不是名字。
   - 這位自己說「我不是某某」、或自己用第三人稱講到這個名字，就不是他。
3. 整場一起看：同一個名字掛到兩個人、同一個人有兩個名字（只有一個是自我介紹時留那個），都不標；
   已經靠聲音認出、或使用者改過名字的人不動，別人也不能拿走他的名字。
4. 名字本身要像名字（looks_like_name）：常見回話（好啊、好的、可以…）、稱謂與親屬（舅舅、小妹…）、
   單獨的職稱（副總、經理…）、含「我、你、的、了、嗎…」這類虛字的片語都不算；姓加職稱（王經理）算。
5. 講電話：那一行以「喂」開頭、提到電話，或下一位接著問「誰打來的」，那一行叫的名字是電話那頭的人，整個名字都不用。
6. 不靠模型的兩種高把握型態（pattern_candidates），一樣要過上面的檢查：
   - 「你是 X…對不對／嗎／吧？」之後，下一位馬上答「對／是／嗯」→ 下一位就是 X。
   - 已認出的「我」問「我是誰？」，下一位答一個名字 → 那是「我」的名字；跟設定的「我的名字」只差幾個音時，
     回傳 heard（原本聽成什麼），由整理流程把逐字稿裡那個寫法改成設定的名字並記下來（可以復原）。
"""
import re
import time

CODES = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
PROMPT_CHARS = 2600       # 每一次給模型的逐字稿上限
MAX_CALLS = 3
TIME_BUDGET_S = 90.0
MAX_TOKENS = 240

GENERIC = {
    "老婆", "老公", "寶貝", "寶寶", "北鼻", "親愛的", "老闆", "老闆娘", "老大", "大哥", "大姐", "大姊", "姐姐", "姊姊", "哥哥", "哥",
    "弟弟", "妹妹", "姐", "姊", "弟", "妹", "媽", "媽媽", "爸", "爸爸", "老爸", "老媽", "阿姨", "叔叔", "伯伯", "阿嬤", "阿公", "奶奶", "爺爺",
    "外婆", "外公", "老師", "同學", "經理", "主管", "先生", "小姐", "太太", "兒子", "女兒", "大家", "各位", "你", "妳", "您", "他", "她", "我",
    "我們", "你們", "兄弟", "朋友", "帥哥", "美女", "老兄", "學長", "學姐", "學姊", "學弟", "學妹", "主任", "醫生", "總經理", "董事長", "執行長",
    "老闆你", "老婆你", "老公你", "寶貝你", "親愛", "小朋友", "小孩", "孩子", "客人", "老鄉", "同事", "組長", "店長", "師傅", "教練",
    "honey", "baby", "babe", "dear", "bro", "sir", "madam", "boss", "guys", "everyone", "mom", "dad", "darling", "sweetie",
    "舅舅", "舅媽", "姑姑", "姑丈", "嬸嬸", "伯母", "阿伯", "阿叔", "姨丈", "表哥", "表姐", "表姊", "表弟", "表妹", "堂哥", "堂姐", "堂姊",
    "堂弟", "堂妹", "外甥", "姪子", "孫子", "孫女", "老弟", "老妹", "小妹", "小弟", "小哥", "小姊姊", "小姐姐", "大嫂", "嫂嫂", "姐夫", "姊夫",
    "妹夫", "弟妹", "公公", "婆婆", "岳父", "岳母", "老爺", "夫人", "太座", "老伴", "女朋友", "男朋友", "女友", "男友", "老闆們", "長官",
    "大大", "前輩", "後輩", "新同事", "新人", "新來的", "實習生", "工讀生", "小編", "客戶", "廠商", "業務", "司機", "老師們", "同學們", "大哥哥", "大姐姐", "小寶", "寶寶們", "乖乖",
}
TITLES = {"經理", "副總", "總經理", "副總經理", "總監", "協理", "處長", "課長", "科長", "主任", "組長", "店長", "董事長", "執行長", "財務長",
          "技術長", "營運長", "老師", "教授", "醫生", "醫師", "律師", "會計師", "老闆", "主管", "秘書", "特助", "助理", "工程師", "設計師",
          "顧問", "部長", "局長", "院長", "校長", "所長", "董事", "總裁", "總", "董", "姐", "姊", "哥", "先生", "小姐", "太太", "女士",
          "manager", "director", "ceo", "cto", "cfo", "coo", "vp", "boss", "teacher", "doctor"}
REPLIES = {"好", "好啊", "好的", "好喔", "好哦", "好吧", "好呀", "好啦", "好好", "好好好", "可以", "可以啊", "沒問題", "對", "對啊", "對呀",
           "對對", "對對對", "是", "是啊", "是的", "嗯", "嗯嗯", "喔", "哦", "欸", "謝謝", "謝啦", "不客氣", "了解", "收到", "沒事", "不用",
           "不要", "沒有", "有", "歡迎", "歡迎歡迎", "請進", "知道", "知道了", "算了", "等等", "等一下", "拜拜", "再見", "掰掰", "早安", "晚安", "辛苦了", "不會",
           "ok", "okay", "yes", "yeah", "yep", "no", "nope", "sure", "thanks", "thank", "sorry", "hi", "hey", "hello", "bye", "fine",
           "right", "well", "the", "and", "you", "me", "what", "who", "why", "how", "this", "that", "good", "great", "nice", "cool"}
NON_NAME_CHARS = set("我你妳您他她牠們的了嗎呢吧啊呀哦喔嗯欸麼誰哪這那是在要會說看想做去吃喝覺得很都也就還沒不")
INTERJECTION = r"(?:欸|誒|嘿|嗨|哈囉|喂|好|對|嗯|那|啊|謝謝你?|謝啦|謝了|辛苦了?|早安|午安|晚安|拜拜|再見|hi|hey|hello|thanks|thank you)"
PARTICLE = r"(?:啊|呀|啦|喔|哦|欸|呢|嗎|耶|唷|嘿|吧|齁|～|~)*"
CLAUSE_SPLIT = re.compile(r"(?:[，,。！!？?；;、\n…]|\.(?=\s|$))+")   # 半形句點只在句尾或後面空白時算
SELF_BEFORE = re.compile(r"(?:我(?:的名字)?(?:是|叫做?|叫作)|我名字(?:是|叫)|叫我|我就是|本人是?|i['’]m|i am|my name is|this is)\s*$", re.I)
SELF_AFTER = re.compile(r"^\s*" + PARTICLE + r"\s*(?:就好了?|就可以了?|就行了?|這邊|在這)?" + PARTICLE + r"\s*$")
# 「叫我…」前面可以有誰在叫（「大家都叫我小林」「你可以叫我阿傑」「朋友叫我 Tom」）：那還是在講自己的名字
CALL_ME_LEAD = re.compile(r"^\s*(?:(?:大家|朋友們?|同事們?|別人|身邊的人|你們?|妳們?|您|各位)\s*(?:都|就|也|可以|通常|平常|一般)*|(?:都|就|也|可以|通常|平常|一般)+)\s*$")
NOT_ME_BEFORE = re.compile(r"我(?:才|又|並|也)?(?:不是|不叫|沒有叫)\s*$")
REPORTED = re.compile(r"(?:說|講|問|寫|回答|回|道|喊|告訴[^，,。]{0,3})\s*[：:，,「『\"“]*\s*$")   # 轉述：「他說：我是…」
ABSENT_AFTER = re.compile(r"^\s*(?:今天|剛剛|現在|這次|等一下)?\s*(?:沒來|沒有來|不在|請假|還沒到|還沒來|在家|出去了|出差|不會來|沒辦法來)")
ROW = re.compile(r"說話人\s*([A-Z])\s*[｜|│丨:：]\s*([^｜|│丨]+?)\s*[｜|│丨]\s*([^｜|│丨]*?)\s*(?:[｜|│丨]\s*(.*?))?\s*$")


def clean_name(raw):
    name = re.sub(r"[\s「」『』\"'“”‘’（）()【】\[\]<>《》：:，,。.！!？?]", "", raw or "")
    name = re.sub(PARTICLE + "$", "", name) if len(name) > 2 else name
    return name


def is_generic(name):
    key = name.casefold()
    if not name or key in GENERIC or len(name) > 12:
        return True
    if re.search(r"說話人|speaker|\d", name, re.I):
        return True
    if re.match(r"大家|各位|你好|您好|妳好", name) or re.fullmatch(r"[哈呵嘿嘻噗齁]+", name):   # 招呼、笑聲
        return True
    # 「我老婆」「你老闆」：代名詞＋稱謂
    if re.fullmatch(r"(?:我|你|妳|他|她|我們|你們)(?:的)?(?:" + "|".join(sorted(map(re.escape, GENERIC), key=len, reverse=True)) + ")", name, re.I):
        return True
    return False


SURNAMES = set("陳林黃張李王吳劉蔡楊許鄭謝郭洪曾邱廖賴徐周葉蘇莊呂江何蕭羅高潘簡朱鍾彭游詹胡施沈余盧梁趙顏柯翁魏孫戴范方宋鄧杜傅侯曹薛丁卓阮馬董温唐藍蔣石古紀姚連馮歐程湯黃田康姜白汪鄒尤巫鐘黎涂龔嚴韓袁金童陸夏柳凃邵錢伍倪溫于譚駱熊任甘秦顧毛章史官萬俞雷粘饒張")
ZODIAC = ("牡羊", "白羊", "金牛", "雙子", "巨蟹", "獅子", "處女", "天秤", "天平", "天蠍", "射手", "人馬", "摩羯", "山羊", "水瓶", "寶瓶", "雙魚")
# 「台中人」「素食者」「實習生」「工程師」這類是身分、出身、職業，不是名字；前面只有一個姓（「林老師」「王醫生」）才算稱呼名字
ROLE_ENDINGS = ("人", "者", "座", "族", "迷", "控", "粉", "學生", "實習生", "研究生", "新生", "工程師", "設計師", "老師", "醫生", "醫師",
                "律師", "會計師", "護理師", "員", "家", "長", "手", "工")
PET_WORDS = re.compile(r"牠|狗|貓|寵物|毛小孩|汪汪|喵|狗狗|貓咪|鸚鵡|兔子|倉鼠")


def is_role(name):
    """身分、出身、職業、星座（不是名字）。"""
    if any(name.startswith(z) for z in ZODIAC) or name.endswith("座"):
        return True
    for end in sorted(ROLE_ENDINGS, key=len, reverse=True):
        if name.endswith(end) and not name.endswith(("先生", "小姐")):
            rest = name[:-len(end)]
            return not (len(rest) == 1 and rest in SURNAMES)
    return False


def looks_like_name(name):
    """像不像人名：中文 2–4 字（或「小／阿／老」加一個字或英文字母）、姓加職稱、或英文名字。回話、稱謂、單獨職稱、
    地名、推託的回答（隨便、秘密）、英文一般字（Lost、Sales、Designer）都不算。"""
    if not name or is_generic(name):
        return False
    key = name.casefold()
    bare = re.sub(r"[啊呀啦喔哦欸呢嘛吧耶唷齁]+$", "", key)   # 「有啦」「好喔」：回話加語尾
    if key in REPLIES or bare in REPLIES or name in TITLES or key in TITLES:
        return False
    if name in NOT_NAME_WORDS or bare in NOT_NAME_WORDS or name in PLACES or PROFANE.search(name):
        return False
    if re.fullmatch(r"[A-Za-z][A-Za-z'\-]{1,14}(?: [A-Za-z][A-Za-z'\-]{1,14})?", name):
        words = name.split()
        return not any(w.casefold() in REPLIES for w in words) and not english_word_not_name(words[0])
    if re.fullmatch(r"[小阿老][A-Za-z]{1,3}", name):
        return True
    if not re.fullmatch(r"[\u4e00-\u9fff]{2,4}", name):
        return False
    if any(ch in NON_NAME_CHARS for ch in name) or is_role(name):
        return False
    for title in sorted(TITLES, key=len, reverse=True):
        if name.endswith(title) and len(name) > len(title):
            rest = name[:-len(title)]
            return 1 <= len(rest) <= 2 and not is_generic(rest)
    return True


# 問名字時常見的推託或一般詞（不是名字）
NOT_NAME_WORDS = {
    "隨便", "隨意", "秘密", "保密", "不告訴你", "不跟你說", "你猜", "猜猜看", "都可以", "都行", "都好", "沒差", "無所謂", "不重要", "不知道",
    "不方便", "匿名", "無名", "無名氏", "路人", "路人甲", "路過", "本人", "是我", "我啦", "某人", "某某", "誰", "沒有名字", "不用了",
    "張三", "李四", "王五", "那個", "這個", "這位", "那位", "一樣", "還好", "普通", "小心", "老樣子",
}
# 粗話與罵人的綽號（「怎麼稱呼？」「小屁孩啦。」）：明顯不是名字，一小份就好，不追求完整
PROFANE = re.compile(r"幹|靠北|靠夭|屁|白[痴癡目]|智障|笨蛋|王八|混蛋|垃圾|廢物|豬頭|[雞機]掰|北七|傻[瓜子]|呆子|阿呆|神經病|"
                     r"(?i:anonymous|\banon\b|unknown|noname|no name|idiot|stupid|dumb|shit|fuck|damn|asshole|loser|whatever|bitch)")
# 地名（「怎麼稱呼？」「台北。」：答的是從哪裡來，不是名字）。台灣縣市、常被提到的區與幾個常見國家城市
PLACES = set("""
台北 臺北 新北 桃園 台中 臺中 台南 臺南 高雄 基隆 新竹 苗栗 彰化 南投 雲林 嘉義 屏東 宜蘭 花蓮 台東 臺東 澎湖 金門 馬祖 連江 台灣 臺灣
林口 板橋 三重 中和 永和 新店 新莊 土城 汐止 淡水 士林 北投 內湖 南港 信義 大安 萬華 文山 天母 竹北 頭份 豐原 鳳山 左營 楠梓 岡山
斗六 員林 羅東 墾丁 西門 東區 大陸 中國 香港 澳門 日本 韓國 美國 英國 法國 德國 東京 大阪 上海 北京 深圳 新加坡 國外 南部 北部 中部 東部
""".split())


# 英文自我介紹後面接的常常是職稱、身分或狀態（「I'm Lost」「我是 Sales」「我是 Designer」），不是名字。
# 不用字典判斷：台灣常用的英文名字很多本身就是字（Lily、Ivy、Sunny、Coco），只擋這兩類。
ROLE_WORDS = set("""
sales salesman saleswoman designer designers engineer engineers developer developers programmer coder marketing marketer manager managers
pm po product intern interns student students teacher teachers boss admin finance accountant accounting lawyer legal doctor nurse
consultant founder cofounder partner analyst lead leader owner editor writer reporter host guest speaker user users customer customers
client clients vendor buyer seller staff member members team hr ops operations operator assistant secretary architect scientist
researcher artist photographer producer director chef driver agent freelancer newbie rookie volunteer supervisor executive officer
president ceo cto cfo coo vp tester qa support service ux ui frontend backend fullstack devops data sales-rep recruiter trainee
lost busy late ready fine tired hungry sorry back home here there done new free sick good ok okay confused alone single married early
available online offline away bored fine sleepy nervous excited happy sad angry serious kidding joking nobody somebody anybody everybody
""".split())


def english_word_not_name(word):
    """英文的職稱、身分、狀態字（Lost、Sales、Designer、Engineers）不是名字。"""
    w = re.sub(r"[^A-Za-z\-]", "", word or "").casefold()
    return bool(w) and (w in ROLE_WORDS or w in NOT_ENGLISH_NAMES or (w.endswith("s") and w[:-1] in ROLE_WORDS))


def answer_looks_like_name(name):
    """「怎麼稱呼？」後面單獨答的那個詞要更像人名才給：中文要姓開頭（林志明、林醫師）或「小／阿／老」加一個字，英文要過常見字檢查。
    「志明」這種只有名、沒有姓的回答寧可不給（推託、地名、一般詞多半是兩個字、沒有姓）。"""
    if not looks_like_name(name):
        return False
    if name.isascii():
        return not (name.isupper() or english_word_not_name(name))
    if re.fullmatch(r"[小阿老][\u4e00-\u9fff]", name):
        return True
    return name[0] in SURNAMES and 2 <= len(name) <= 4


PHONE_LINE = re.compile(r"^\s*(?:喂|餵)|電話|打給|打來|撥給")
PHONE_REPLY = re.compile(r"誰打來|打來的|誰的電話|講電話|誰啊[？?]?\s*$")


def is_phone_line(lines, i):
    """這一行看起來是在講電話（叫的是電話那頭的人）。"""
    if PHONE_LINE.search(lines[i]["text"]):
        return True
    return i + 1 < len(lines) and lines[i + 1]["speaker"] != lines[i]["speaker"] and bool(PHONE_REPLY.search(lines[i + 1]["text"]))


def _finditer(name, text):
    flags = re.I if name.isascii() else 0
    edge_l = r"(?<![A-Za-z])" if name[:1].isascii() and name[:1].isalpha() else ""
    edge_r = r"(?![A-Za-z])" if name[-1:].isascii() and name[-1:].isalpha() else ""
    return list(re.finditer(edge_l + re.escape(name) + edge_r, text, flags))


def occurrences(name, text):
    """這一行裡每一次出現的用法："self"（自我介紹）、"not_me"（我不是）、"vocative"（叫他）、"absent"（說他不在）、"mention"（其他）。"""
    out = []
    for m in _finditer(name, text):
        a, b = m.start(), m.end()
        left_cut = max([0] + [x.end() for x in CLAUSE_SPLIT.finditer(text, 0, a)])
        right_m = CLAUSE_SPLIT.search(text, b)
        right_cut = right_m.start() if right_m else len(text)
        left, right = text[left_cut:a], text[b:right_cut]
        intro = SELF_BEFORE.search(left)
        lead = left[:intro.start()] if intro else ""
        if intro and not re.fullmatch(r"\s*(?:" + INTERJECTION + r"|你好|大家好|各位好|您好|嗨大家|哈囉大家)?\s*", lead, re.I) and not (
                intro.group(0).lstrip().startswith("叫我") and CALL_ME_LEAD.match(lead)):
            intro = None   # 「等一下我叫小美」「然後我叫他」：我叫前面還有別的事，不是自我介紹（「大家都叫我小林」可以）
        quoted = text[:a].count("「") > text[:a].count("」") or text[:a].count("『") > text[:a].count("』") or text[:a].count("“") > text[:a].count("”")
        if intro and SELF_AFTER.match(right) and not quoted and not REPORTED.search(text[:left_cut + intro.start()]):
            out.append("self")
        elif NOT_ME_BEFORE.search(left):
            out.append("not_me")
        elif ABSENT_AFTER.match(text[b:]):
            out.append("absent")
        elif re.fullmatch(r"\s*(?:" + INTERJECTION + r"\s*)*", left, re.I) and (
                re.fullmatch(r"\s*" + PARTICLE + r"\s*", right) or re.match(r"\s*(?:你|妳|您)", right)):
            out.append("vocative")
        else:
            out.append("mention")
    return out


def build_lines(paragraphs, labels, skip=()):
    """[{n, speaker, text}]：有說話人、不是失敗段的段落，每段一行。"""
    lines = []
    for p in paragraphs:
        who = p.get("speaker")
        if p.get("failed") or not who or who not in labels or who in skip:
            continue
        lines.append({"n": len(lines) + 1, "speaker": who, "text": p["text"], "start": p.get("start"), "end": p.get("end")})
    return lines


def pick_windows(lines, limit=PROMPT_CHARS, max_calls=MAX_CALLS):
    """短的整場給；長的挑可能有名字的行（自我介紹、句首或句尾叫人）加上下一行，切成幾次。"""
    total = sum(len(l["text"]) + 12 for l in lines)
    if total <= limit:
        return [lines] if lines else []
    want = set()
    for i, l in enumerate(lines):
        clauses = [c for c in CLAUSE_SPLIT.split(l["text"]) if c.strip()]
        if re.search(r"我是|我叫|叫我|名字|I'm|my name", l["text"], re.I) or any(len(c.strip()) <= 6 for c in clauses):
            want.update({i, i + 1})
    picked = [lines[i] for i in sorted(want) if i < len(lines)]
    windows, cur, size = [], [], 0
    for l in picked:
        cost = min(len(l["text"]), 300) + 12
        if cur and size + cost > limit:
            windows.append(cur)
            cur, size = [], 0
            if len(windows) >= max_calls:
                break
        cur.append(l)
        size += cost
    if cur and len(windows) < max_calls:
        windows.append(cur)
    return windows


SYSTEM = "你是會議逐字稿的校對助手。只根據逐字稿裡實際出現的字回答，不猜測、不解釋。一律使用台灣繁體中文。"


def prompt(window, codes):
    rows = "\n".join(f"［{l['n']}］說話人 {codes[l['speaker']]}：{l['text'][:300]}" for l in window)
    return ("以下是一段對話的逐字稿，每行開頭是行號和說話人代號。請找出說話人的名字，只能根據逐字稿裡真的出現的稱呼：\n"
            "- 自我介紹：說話人自己說「我是某某」「我叫某某」。\n"
            "- 被稱呼：別人叫名字跟他說話（例如「小美，你覺得呢？」）。名字屬於被叫的那一位，不是說這句話的人。\n"
            "- 只是提到不在場的人，或「老婆」「老公」「老闆」「寶貝」這類稱謂，都不算名字。\n"
            "- 沒有把握就不要列。\n"
            "每找到一個寫一行，格式固定：說話人代號｜名字｜根據的行號（用逗號分開）｜自我介紹或被稱呼\n"
            "例如：說話人 B｜小美｜3,5｜被稱呼\n"
            "一個都找不到就只回「無」。\n\n【逐字稿】\n" + rows)


def parse(raw, codes_back):
    out = []
    for line in (raw or "").splitlines():
        m = ROW.search(line.strip().lstrip("-*•・ "))
        if not m or m.group(1) not in codes_back:
            continue
        nums = [int(x) for x in re.findall(r"\d{1,4}", m.group(3) or "")]
        kind = "self" if "自我" in (m.group(4) or "") else "addressed" if "稱呼" in (m.group(4) or "") or "叫" in (m.group(4) or "") else None
        out.append({"speaker": codes_back[m.group(1)], "name": clean_name(m.group(2)), "lines": nums, "kind": kind})
    return out


def next_speaker(lines, i):
    """緊接著第 i 行開口的是誰（同一個人接著講就是 None：叫完名字自己又講下去，可能是在講電話、喊別人）。"""
    if i + 1 < len(lines) and lines[i + 1]["speaker"] != lines[i]["speaker"]:
        return lines[i + 1]["speaker"]
    return None


SAID_SURNAME = re.compile(r"我姓\s*([^\s，,。！!？?啦喔哦啊呀欸])")
ENGLISH_INTRO = re.compile(r"(?:我是|我叫|叫我|i['’]m|i am|my name is)\s*([A-Z][a-z]{1,14})(?![A-Za-z])", re.I)
# 英文自我介紹補建議時不算名字的字（寧可少給）：稱謂、常見形容詞與狀態、常見公司與產品、地名
NOT_ENGLISH_NAMES = set("""
dr mr ms mrs miss prof sir madam mister doctor
fine good sorry late here there ready back done busy ok okay sure happy glad home free new boss tired hungry right well great
cool alive open available everyone all yes no in out on off going coming sick sad excited serious kidding just not so very
anonymous anon unknown noname nobody idiot stupid dumb shit fuck damn asshole loser whatever bitch
admin manager user guest host team staff intern student teacher
google apple microsoft meta amazon facebook uber line siri alexa chatgpt openai claude gemini netflix tesla nvidia samsung sony
asus acer iphone android youtube instagram threads twitter tiktok spotify zoom teams slack notion
taipei taiwan taichung tainan kaohsiung japan america china english chinese
""".split())
NOT_NAME_AFTER = re.compile(r"^\s*(?:的|人|用戶|使用者|那邊|這邊|公司|的人|了|幫|來|去|粉|迷)")


def _surname(name):
    """中文名字的姓（「林小美」「小林」「阿陳」「王經理」）；看不出來就 None。"""
    n = (name or "").strip()
    if not n or n.isascii():
        return None
    if n[0] in "小阿老" and len(n) == 2:
        return n[1] if n[1] in SURNAMES else None
    return n[0] if n[0] in SURNAMES else None


def surname_conflict(name, who, lines):
    """這位自己說了「我姓林」，提名的名字卻是別的姓（「小陳」）→ True。"""
    sn = _surname(name)
    if not sn:
        return False
    said = {m.group(1) for l in lines if l["speaker"] == who for m in SAID_SURNAME.finditer(l["text"])}
    return bool(said) and sn not in said


def english_intro_candidates(lines):
    """「我是 Daniel」「I'm Tina」這種英文名字的自我介紹（小模型常漏掉）。只當候選，照樣過 check_candidate。"""
    out = []
    for l in lines:
        for m in ENGLISH_INTRO.finditer(l["text"]):
            name = m.group(1)
            if (not name[0].isupper() or name.isupper() or name.casefold() in NOT_ENGLISH_NAMES
                    or NOT_NAME_AFTER.match(l["text"][m.end():])):
                continue   # 縮寫（PM）、稱謂（Dr.）、常見字（Late、Ready）、公司（Google）、「我是 Google 的」
            if looks_like_name(name) and not is_generic(name):
                out.append({"speaker": l["speaker"], "name": name, "lines": [l["n"]]})
    return out


def answers_name_question(lines, i):
    """第 i 行是在回答上一位問的「怎麼稱呼？」「你叫什麼名字？」：那一行的名字是答話的人自己的，不是在叫下一位。"""
    return i > 0 and lines[i - 1]["speaker"] != lines[i]["speaker"] and bool(ASK_YOUR_NAME.search(_last_sentence(lines[i - 1]["text"])))


def surname_intro_candidates(lines):
    """「我姓林，大家叫我小林」「我姓陳，我是陳大文」：同一行先說了姓、再自我介紹一個帶這個姓的名字（小林、阿陳、林醫師、陳大文），
    小模型常漏掉。只當候選，照樣過 check_candidate。"""
    out = []
    for l in lines:
        said = {m.group(1) for m in SAID_SURNAME.finditer(l["text"])}
        if not said:
            continue
        for m in re.finditer(r"(?:我是|我叫做?|叫我)\s*([\u4e00-\u9fff]{2,4})", l["text"]):
            name = clean_name(m.group(1))
            for cut in range(len(name), 1, -1):   # 「小林就好」「林大文啦」：從長到短試，取第一個像名字、又帶這個姓的
                part = name[:cut]
                if _surname(part) in said and looks_like_name(part):
                    out.append({"speaker": l["speaker"], "name": part, "lines": [l["n"]]})
                    break
    return out


def check_candidate(cand, lines, people):
    """回傳 (證據種類 "self"/"addressed", 引用的行號) 或 (None, 原因)。people：在場（有說話）的說話人編號。"""
    name, who = cand["name"], cand["speaker"]
    if is_generic(name):
        return None, "generic"
    if not looks_like_name(name):
        return None, "not_a_name"
    if who not in people:
        return None, "unknown_speaker"
    if surname_conflict(name, who, lines):
        return None, "surname_conflict"
    by_n = {l["n"]: i for i, l in enumerate(lines)}
    cited = sorted({by_n[n] for n in cand["lines"] if n in by_n})   # 同一行寫兩次只算一次
    cited = [i for i in cited if _finditer(name, lines[i]["text"])]
    if not cited:
        return None, "not_in_cited_lines"
    # 整場的反證
    for j, l in enumerate(lines):
        kinds = occurrences(name, l["text"])
        if "absent" in kinds:
            return None, "absent"
        if kinds and is_phone_line(lines, j):
            return None, "phone"
        if l["speaker"] == who and ("not_me" in kinds or "mention" in kinds or "vocative" in kinds):
            return None, "self_contradiction"
        if kinds and any(PET_WORDS.search(lines[k]["text"]) for k in range(max(0, j - 2), min(len(lines), j + 3))):
            return None, "pet"
    self_lines, addressed = [], []
    for i in cited:
        l = lines[i]
        kinds = occurrences(name, l["text"])
        if l["speaker"] == who and "self" in kinds:
            nxt = lines[i + 1] if i + 1 < len(lines) else None
            if SARCASM.search(l["text"]) or (nxt and nxt["speaker"] != who and NEGATE_NEXT.search(nxt["text"])):
                continue   # 「對啦對啦，我是林書豪」「最好是」：玩笑，不是自我介紹
            self_lines.append(l["n"])
        elif (l["speaker"] != who and "vocative" in kinds and next_speaker(lines, i) == who and not ANSWERS_FOR_OTHER.search(lines[i + 1]["text"])
              and not NEGATE_NEXT.search(lines[i + 1]["text"]) and not SARCASM.search(lines[i + 1]["text"])
              and not answers_name_question(lines, i)):
            addressed.append(l["n"])   # 叫了名字、下一個開口的就是他（兩人對話一次就夠，三人以上要兩次）
    if self_lines:
        return "self", self_lines
    if addressed and (len(people) == 2 or len(addressed) >= 2):
        return "addressed", addressed
    return None, "weak"


def _edit_distance(a, b):
    prev = list(range(len(b) + 1))
    for i, x in enumerate(a, 1):
        cur = [i]
        for j, y in enumerate(b, 1):
            cur.append(min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (x != y)))
        prev = cur
    return prev[-1]


def _sound_key(word):
    """英文名字的粗略讀音：小寫、相近的子音併成一個（m/n、b/p、d/t、g/k/c/q、v/f、z/s/x），母音拿掉（保留第一個字母的位置）。"""
    w = re.sub(r"[^a-z]", "", word.casefold()).replace("ph", "f")
    w = w.translate(str.maketrans("mbdgcqvzx", "nptkkkfss"))
    if not w:
        return ""
    body = re.sub(r"[aeiouyhw]", "", w[1:])
    key = w[0] + body
    return re.sub(r"(.)\1+", r"\1", key)


def _syllables(word):
    return len(re.findall(r"[aeiouy]+", word.casefold()))


def sounds_close(heard, name):
    """聽到的寫法跟設定的名字「只差幾個音」（只產生建議，不會自己改）：
    英文：相近子音併起來的讀音骨架一樣、音節數一樣、長度最多差一個字母（Brandin／Brandon）。
    中文：本機沒有讀音資料，同音字判不出來，一律不算。完全一樣不算。"""
    a, b = (heard or "").strip(), (name or "").strip()
    if not a or not b or a.casefold() == b.casefold():
        return False
    if re.fullmatch(r"[A-Za-z]{3,}", a) and re.fullmatch(r"[A-Za-z]{3,}", b):
        return (_sound_key(a) == _sound_key(b) and len(_sound_key(b)) >= 3 and _syllables(a) == _syllables(b)
                and abs(len(a) - len(b)) <= 1)
    return False


ASK_YOUR_NAME = re.compile(r"(?:怎麼稱呼|貴姓|你叫什麼(?:名字)?|你的名字是|請問你是|你是哪位|你哪位)\s*[？?]?\s*$")
ASK_WHO_AM_I = re.compile(r"(?:我是誰|我叫什麼(?:名字)?|你知道我是誰嗎|我的名字是什麼)\s*[？?]?\s*$")
YES_CLEAN = re.compile(r"^\s*(?:對|是|沒錯|對對|是的|我是|對，我是|yes|yeah|yep)(?:啊|呀|啦|喔|哦|欸)?\s*(?:[，,。！!]|$)", re.I)
SARCASM = re.compile(r"才怪|最好是|騙你|亂講|開玩笑|是啦是啦|對啦對啦|好啦好啦|你最會|少來|怎麼可能")
NEGATE_NEXT = re.compile(r"^\s*(?:最好是|亂講|亂說|才怪|騙人|錯|不是|不對|屁|少來|哪有|你想太多|才不是)")
REPORTED = re.compile(r"(?<!請)問|說|以為|猜|聽說|這麼|那麼|好像|簡直|根本|像")
THIRD_PERSON = re.compile(r"(?:他|她)(?:就)?是|(?:幫|替)(?:他|她)")
ANSWERS_FOR_OTHER = re.compile(r"(?:幫|替)(?:他|她)|^[^，,。]{0,6}(?:他|她)(?:去|不在|在忙|剛|就是|是)")
ASK_ARE_YOU = re.compile(r"你是\s*([^，,。！!？?\s]{1,12}?)\s*(?:[，,].{0,12})?(?:對不對|對吧|是不是|是嗎|嗎|吧|嘛)\s*[？?]?\s*$")
YES = re.compile(r"^\s*(?:對|是|嗯|沒錯|yes|yeah|yep)(?!不)", re.I)
NO_WORDS = re.compile(r"不是|不對|沒有|才不|錯")


def _last_sentence(text):
    parts = [p for p in re.split(r"(?<=[。！!？?])", text or "") if p.strip()]
    return parts[-1].strip() if parts else ""


def _answer_name(text):
    """一句簡短的回答裡的名字（「Brandin。」「是小美啊」「你是 Amy」）；不是就 None。"""
    t = re.sub(r"[。！!？?，,、.\s]+$", "", (text or "").strip())
    t = re.sub(r"^(?:你是|你叫|是|叫)\s*", "", t)
    t = re.sub(PARTICLE + "$", "", t).strip()
    return t if t and looks_like_name(t) and len(t) <= 15 else None


def pattern_candidates(lines, me=None):
    """不靠模型的高把握型態。回傳 [{"speaker","name","lines","kind","heard"?}]（kind："confirmed"／"asked"）。"""
    out = []
    for i in range(len(lines) - 1):
        cur, nxt = lines[i], lines[i + 1]
        if nxt["speaker"] == cur["speaker"]:
            continue
        last = _last_sentence(cur["text"])
        after = lines[i + 2] if i + 2 < len(lines) else None
        # 問的人接著說「最好是」「亂講」「錯」：是玩笑或答錯
        negated = bool(after and after["speaker"] == cur["speaker"] and NEGATE_NEXT.search(after["text"]))
        m = ASK_ARE_YOU.search(last)
        if m and not negated and not REPORTED.search(last[:m.start()]):
            name = clean_name(m.group(1))
            reply = nxt["text"]
            ok = (YES_CLEAN.match(reply) and not NO_WORDS.search(reply[:8]) and not SARCASM.search(reply)
                  and name + "的" not in reply and looks_like_name(name))
            if ok:
                if THIRD_PERSON.search(reply):
                    # 第三個人代答「對，他就是」：名字是下一位開口、而且不是問的人也不是代答的人
                    if after and after["speaker"] not in (cur["speaker"], nxt["speaker"]):
                        out.append({"speaker": after["speaker"], "name": name, "lines": [cur["n"], nxt["n"], after["n"]], "kind": "confirmed"})
                else:
                    out.append({"speaker": nxt["speaker"], "name": name, "lines": [cur["n"], nxt["n"]], "kind": "confirmed"})
        y = ASK_YOUR_NAME.search(last)
        if y and not negated and not REPORTED.search(last[:y.start()]):
            name = _answer_name(nxt["text"])
            # 只收單獨一個名字的回答（「Kevin.」「我是林小美」）；要更像人名（姓開頭、英文過常見字檢查），推託、地名、一般詞不給
            if name and not SARCASM.search(nxt["text"]) and answer_looks_like_name(name):
                out.append({"speaker": nxt["speaker"], "name": name, "lines": [cur["n"], nxt["n"]], "kind": "confirmed"})
        w = ASK_WHO_AM_I.search(last) if me and cur["speaker"] == me else None
        if w and not negated:
            prefix = re.sub(r"[，,、\s]+", "", last[:w.start()])
            name = _answer_name(nxt["text"])
            if name and len(prefix) <= 4 and not REPORTED.search(prefix) and not SARCASM.search(nxt["text"]):
                out.append({"speaker": me, "name": name, "lines": [cur["n"], nxt["n"]], "kind": "asked"})
    return out


def _with_spans(out, lines):
    """每個推測附上證據那幾行的時間（[[開始秒, 結束秒]]），給畫面「聽那兩句」用；不帶文字。"""
    by_n = {l["n"]: l for l in lines}
    for row in out.values():
        row["at"] = [[by_n[n]["start"], by_n[n]["end"]] for n in row.get("lines") or []
                     if n in by_n and by_n[n].get("start") is not None]
    return out


def guess_names(paragraphs, info, generate, fixed_names=None, time_budget_s=TIME_BUDGET_S, clock=time.monotonic, my_name=None):
    """paragraphs：有 speaker 的段落；info：speakers.json 的內容。回傳 (assignments, stats)。
    assignments：{說話人編號: {"name","kind","lines"}}；stats 只有數字與原因代碼（可以寫進 process.json）。
    fixed_names：已經確定、別人不能拿走的名字（我的名字、記住的人）。任何錯誤都只回空，不丟例外。"""
    stats = {"calls": 0, "proposed": 0, "accepted": 0, "rejected": {}, "error": None}
    try:
        speakers = [sp for sp in info.get("speakers") or [] if not sp["id"].endswith(":all")]
        labels = {sp["id"]: sp["label"] for sp in speakers}
        known = {sp["id"] for sp in speakers if sp.get("name") and sp.get("name_source") != "inferred"}
        me = next((sp["id"] for sp in speakers if sp.get("is_me")), None)
        my_name = (my_name or "").strip() or None
        taken = {(n or "").strip().casefold() for n in list(fixed_names or []) + [my_name] if n}
        taken |= {sp["name"].strip().casefold() for sp in speakers if sp["id"] in known}
        lines = build_lines(paragraphs, labels)
        people = {l["speaker"] for l in lines}
        if len(people) < 2:
            stats["skipped"] = "nobody_to_name"
            return {}, stats
        out = {}
        # 「我是誰？」→ 對方答的名字是我的；跟設定的名字只差幾個音，就記下聽錯的寫法（由整理流程改正，可以復原）
        patterns = pattern_candidates(lines, me)
        stats["patterns"] = len(patterns)
        for c in patterns:
            if c["kind"] != "asked":
                continue
            if my_name and sounds_close(c["name"], my_name):
                out[me] = {"name": my_name, "kind": "asked", "lines": c["lines"], "heard": c["name"]}
                stats["heard_fixed"] = 1
            elif me not in known and c["name"].casefold() not in taken and not my_name:
                out[me] = {"name": c["name"], "kind": "asked", "lines": c["lines"]}
        if me in out and out[me].get("heard") is None:
            taken.add(out[me]["name"].casefold())
        if not (people - known - set(out)):
            stats["accepted"] = len(out)
            return _with_spans(out, lines), stats
        codes = {who: CODES[i] for i, who in enumerate(sorted(people, key=lambda w: min(l["n"] for l in lines if l["speaker"] == w)))
                 if i < len(CODES)}
        back = {c: w for w, c in codes.items()}
        started = clock()
        cands = ([dict(c, from_pattern=True) for c in patterns if c["kind"] == "confirmed"] + english_intro_candidates(lines)
                 + surname_intro_candidates(lines))
        for window in (pick_windows(lines) if generate is not None else []):
            if clock() - started > time_budget_s:
                stats["error"] = "time_budget"
                break
            stats["calls"] += 1
            try:
                raw = generate(SYSTEM, prompt(window, codes), MAX_TOKENS)
            except Exception as exc:
                stats["error"] = type(exc).__name__
                break
            cands += parse(raw, back)
        stats["proposed"] = len(cands)
        accepted = {}
        known = known | {w for w, row in out.items() if row.get("heard") is None}

        def reject(why):
            stats["rejected"][why] = stats["rejected"].get(why, 0) + 1

        for c in cands:
            if c["name"].casefold() in taken:
                reject("name_taken")
                continue
            if c.get("from_pattern"):
                # 「你是 X 對不對？」「對。」：名字要像名字、這個人還沒有名字、整場沒有反證（不在場、講電話、他自己說不是）
                who = c["speaker"]
                if who in known or not looks_like_name(c["name"]) or is_generic(c["name"]) or surname_conflict(c["name"], who, lines):
                    reject("pattern_rejected")
                    continue
                bad = False
                for j, l in enumerate(lines):
                    kinds = occurrences(c["name"], l["text"])
                    own_answer = l["speaker"] == who and l["n"] in c["lines"]   # 「怎麼稱呼？」「Kevin.」：答的那一行本身不算叫人
                    if "absent" in kinds or (kinds and is_phone_line(lines, j)) or (l["speaker"] == who and ("not_me" in kinds or ("vocative" in kinds and not own_answer))):
                        bad = True
                if bad:
                    reject("pattern_rejected")
                    continue
                row = accepted.setdefault((who, c["name"].casefold()), {"name": c["name"], "kind": "confirmed", "lines": []})
                row["lines"] = sorted(set(row["lines"]) | set(c["lines"]))
                continue
            # 模型說的「是誰」不採信：用它提的名字與行號，每一位都照規則查一次，剛好一位成立才算
            # （小模型最常把被叫的名字掛到叫人的那一位身上）
            passing, why = [], None
            for who in sorted(people - known):
                kind, detail = check_candidate({**c, "speaker": who}, lines, people)
                if kind:
                    passing.append((who, kind, detail))
                elif who == c["speaker"]:
                    why = detail
            if len(passing) != 1:
                reject("ambiguous" if passing else (why or ("already_known" if c["speaker"] in known else "no_evidence")))
                continue
            who, kind, detail = passing[0]
            if who != c["speaker"]:
                stats["retargeted"] = stats.get("retargeted", 0) + 1
            row = accepted.setdefault((who, c["name"].casefold()), {"name": c["name"], "kind": kind, "lines": []})
            if kind == "self":
                row["kind"] = "self"
            row["lines"] = sorted(set(row["lines"]) | set(detail))
        by_name, by_speaker = {}, {}
        for (who, key), row in accepted.items():
            by_name.setdefault(key, set()).add(who)
            by_speaker.setdefault(who, []).append(row)
        for who, rows in by_speaker.items():
            rows = [r for r in rows if len(by_name[r["name"].casefold()]) == 1]
            if len(rows) != len(by_speaker[who]):
                reject("name_on_two_people")
            if who in out:
                continue
            if len(rows) > 1:
                selfs = [r for r in rows if r["kind"] in ("self", "confirmed")]
                if len(selfs) == 1:
                    rows = selfs
                else:
                    reject("two_names_one_person")
                    continue
            if rows:
                out[who] = rows[0]
        stats["accepted"] = len(out)
        return _with_spans(out, lines), stats
    except Exception as exc:  # 推測名字壞掉不能拖垮整理
        stats["error"] = f"{type(exc).__name__}"
        return {}, stats
