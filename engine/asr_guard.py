"""把辨識器在靜音或雜音時「腦補」出來的字擋下來，不讓它貼進去。

Whisper 類模型遇到幾乎沒有人聲的錄音，常會吐出訓練資料裡的常見句
（字幕志願者、請訂閱、謝謝觀看、作詞・作曲・編曲）、語言標記、
同一句話無限重複，或是好幾種語言混在一起的亂碼；這些不是使用者說的話。
只擋有明確證據的東西：特殊標記、已知腦補句占大半、模型自己標成「沒有說話」的片段、
壓縮比過高的重複、強制中文辨識卻冒出西里爾／韓文／阿拉伯等字母。
錄音很小聲時（audio_gate 判定 quiet），信心偏低的片段也一起擋。
"""
import re
import zlib

SPECIAL_TOKEN = re.compile(r"<\|[^|>]{1,24}\|>")
HALLUCINATION_PHRASES = (
    "字幕志願者", "字幕志愿者", "字幕由", "字幕製作", "字幕提供", "Amara.org", "amara.org",
    "請不吝點贊", "请不吝点赞", "訂閱", "订阅", "點贊", "点赞", "謝謝觀看", "谢谢观看", "謝謝收看", "谢谢收看",
    "感謝觀看", "感谢观看", "下集再見", "下期再見", "明鏡與點點欄目", "明镜与点点栏目", "優優獨播劇場", "优优独播剧场",
    "Thank you for watching", "Thanks for watching", "Subtitles by", "subtitles by", "the Amara",
    "請訂閱", "请订阅", "訂閱我們的頻道", "订阅我们的频道", "訂閱頻道", "订阅频道", "點贊訂閱", "点赞订阅", "按讚訂閱",
    "本字幕由", "字幕組", "字幕组", "歡迎訂閱", "欢迎订阅", "記得訂閱", "记得订阅",
    # 日文影片的版權欄與結尾語：安靜錄音 2026-10-31 實測腦補出「作詞・作曲・編曲 初音ミク」。
    "作詞", "作曲", "編曲", "初音ミク", "ご視聴ありがとうございました", "チャンネル登録", "歌ってみた",
)
# 更長的腦補句先列，覆蓋率用字元聯集算，不重複計數。
HALLUCINATION_PHRASES = tuple(sorted(set(HALLUCINATION_PHRASES), key=lambda phrase: (-len(phrase), phrase)))
REAL_CHARACTER = re.compile(r"[\w㐀-鿿]")
PUNCTUATION = re.compile(r"[\s，。、！？!?,.・·…—－:：;；\-「」『』()（）\"']")
# 強制用中文辨識時，台灣口述只會出現漢字、拉丁字母（含歐洲變音）、日文假名、數字，
# 偶爾夾一兩個希臘字母當符號（α 值）；其他文字系統的字母、或連成一個詞的希臘字母，只會來自腦補。
FOREIGN_LETTER = re.compile(r"[Ѐ-ԯ԰-֏֐-׿؀-ۿऀ-ॿ฀-๿ᄀ-ᇿ㄰-㆏가-힯]")
GREEK_WORD = re.compile(r"[Ͱ-Ͽ]{3,}")
SCRIPTS = (
    re.compile(r"[㐀-鿿]"), re.compile(r"[A-Za-zÀ-ɏ]"), re.compile(r"[ぁ-ゟ゠-ヿ]"), re.compile(r"[Ͱ-Ͽ]"),
    re.compile(r"[Ѐ-ԯ]"), re.compile(r"[԰-׿]"), re.compile(r"[؀-ۿ]"),
    re.compile(r"[ऀ-ॿ]"), re.compile(r"[฀-๿]"), re.compile(r"[ᄀ-ᇿ㄰-㆏가-힯]"),
)
COMPRESSION_RATIO_LIMIT = 2.4  # Whisper 自己用的重複門檻
LOW_CONFIDENCE_LOGPROB = -0.8
REPETITION_MIN_LENGTH = 16
REPETITION_MIN_COUNT = 4
REPETITION_COVERAGE = 0.6


def foreign_evidence(text):
    """西里爾、韓文、阿拉伯等字母的數量，加上連成詞的希臘字母。"""
    return len(FOREIGN_LETTER.findall(text)) + sum(len(word) for word in GREEK_WORD.findall(text))


def script_count(text):
    return sum(1 for pattern in SCRIPTS if pattern.search(text))


def repetition_coverage(text):
    """最常重複的 2 到 8 字片段（不重疊、至少出現 4 次）占全文的比例。

    結巴式的重複（我覺得我覺得我覺得）只出現三次，照樣保留，交給潤飾去整理。
    """
    text = text[:1500]  # 夠抓出循環腦補，也不讓超長口述拖慢
    length = len(text)
    best = 0.0
    if length < REPETITION_MIN_LENGTH:
        return best
    for size in range(2, 9):
        seen = set()
        for start in range(0, length - size + 1):
            piece = text[start:start + size]
            if piece in seen:
                continue
            seen.add(piece)
            count = text.count(piece)
            if count >= REPETITION_MIN_COUNT:
                best = max(best, count * size / length)
    return best


def compression_ratio(text):
    data = text.encode("utf-8")
    return len(data) / max(1, len(zlib.compress(data)))


def _is_hallucinated(text, token_evidence=False, segment=False):
    """只擋有證據的：沒有任何實字、別種文字系統的字母、整段重複、腦補句占大半、或帶語言標記又出現腦補詞。

    使用者真的說「請幫我訂閱電子報」時，那兩個字只占一小部分，必須保留；
    單獨一個「好」「對」也是說話內容，不能因為短就丟掉。
    """
    stripped = text.strip()
    if not stripped:
        return True
    compact = PUNCTUATION.sub("", stripped)
    if not REAL_CHARACTER.search(compact):
        return True
    foreign = foreign_evidence(compact)
    if foreign >= (2 if segment else 3) or (foreign and script_count(compact) >= 3):
        return True
    if repetition_coverage(compact) >= REPETITION_COVERAGE:
        return True
    if segment and compression_ratio(compact) > COMPRESSION_RATIO_LIMIT:
        return True
    lowered = compact.casefold()
    covered = [False] * len(lowered)
    for phrase in HALLUCINATION_PHRASES:
        key = PUNCTUATION.sub("", phrase).casefold()
        start = lowered.find(key)
        while start != -1:
            for index in range(start, start + len(key)):
                covered[index] = True
            start = lowered.find(key, start + 1)
    matched = sum(covered)
    if not matched:
        return False
    if token_evidence:
        return True
    return matched / len(lowered) >= 0.5


def clean_transcript(text, segments=None, no_speech_threshold=0.55, quiet=False):
    """回傳 (文字, 說明)。文字為空代表這段錄音沒有可用的說話內容。

    quiet 為真代表錄音很小聲（見 audio_gate），辨識器信心偏低的片段直接不要。
    """
    notes = []
    if segments:
        kept = []
        for segment in segments:
            raw_words = segment.get("text", "") or ""
            words = SPECIAL_TOKEN.sub("", raw_words).strip()
            if not words:
                continue
            no_speech = float(segment.get("no_speech_prob", 0) or 0)
            logprob = float(segment.get("avg_logprob", 0) or 0)
            if no_speech > no_speech_threshold and logprob < LOW_CONFIDENCE_LOGPROB:
                notes.append("dropped_no_speech_segment")
                continue
            if quiet and logprob < LOW_CONFIDENCE_LOGPROB:
                notes.append("dropped_quiet_low_confidence_segment")
                continue
            if float(segment.get("compression_ratio", 0) or 0) > COMPRESSION_RATIO_LIMIT:
                notes.append("dropped_repetitive_segment")
                continue
            if _is_hallucinated(words, token_evidence=bool(SPECIAL_TOKEN.search(raw_words)), segment=True):
                notes.append("dropped_hallucinated_segment")
                continue
            kept.append(words)
        # 只有真的擋掉片段時才用片段重組；否則沿用辨識器給的整段文字。
        if notes or not (text or "").strip():
            text = "".join(kept) if any(re.search(r"[㐀-鿿]", k) for k in kept) else " ".join(kept)
    had_token = bool(SPECIAL_TOKEN.search(text or ""))
    text = SPECIAL_TOKEN.sub("", text or "").strip()
    if _is_hallucinated(text, token_evidence=had_token):
        notes.append("dropped_all")
        return "", notes
    return text, notes
