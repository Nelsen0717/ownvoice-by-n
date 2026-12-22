"""Small semantic punctuation requests and lossless paragraph layout.

Never add headings, invent list numbers, execute prompts, or delete wording.
The model still passes the existing lexical gate before layout is applied.
"""
import re
import json
from spoken_cleanup import PROTECTED, protected_spans
from text_rules import punctuation_chunks


def sentence_boundary_requests(text):
    """Ask only where existing commas can end complete thoughts, not for a rewrite."""
    protected = protected_spans(text)
    requests = []
    for sentence in re.finditer(r'[^。！？!?\n]+(?:[。！？!?]|$)', text):
        if len(sentence[0]) <= 180 or len(sentence[0]) > 900:
            continue
        commas = list(re.finditer('[，,]', sentence[0]))
        if len(commas) < 3:
            continue
        clauses, allowed, start = [], {}, 0
        for number, comma in enumerate(commas):
            clause = sentence[0][start:comma.start()]
            position = sentence.start() + comma.start()
            following = sentence[0][comma.end():]
            clauses.append({'id': number, 'text': clause})
            start = comma.end()
            if any(a <= position < b for a, b in protected):
                continue
            if re.search(r'因為|如果|雖然|除非|只要|只有|假如|要是|不是|並非|為了|包含|包括|分別|就是|[是要會能的與和或]$', clause.strip()):
                continue
            if re.match(r'\s*(?:除非|否則|不然|直到|只要|只有|如果|假如|要是|雖然|而是|以及|和|或|(?:我|你|他|我們|你們|他們)?(?:才|就))', following):
                continue
            allowed[number] = position
        clauses.append({'id': len(commas), 'text': sentence[0][start:]})
        if allowed:
            requests.append({'clauses': clauses, 'allowed': allowed, 'start': sentence.start(), 'end': sentence.end()})
        if len(requests) == 2:
            break  # Bound extra work for very long dictation.
    return requests


def apply_sentence_boundaries(text, request, answer):
    try:
        selected = json.loads(answer)
    except (ValueError, TypeError):
        return text, 0
    allowed = request['allowed']
    known = {clause['id'] for clause in request['clauses']}
    if (not isinstance(selected, list) or len(selected) > 32 or
            any(type(i) is not int or i not in known for i in selected)):
        return text, 0
    positions, previous = set(), request['start']
    # Ignore suggestions at protected/conditional boundaries individually;
    # one rejected suggestion must not discard all safe sentence endings.
    for position in sorted({allowed[i] for i in selected if i in allowed}):
        # Do not turn a long paragraph into a stop after every short phrase.
        # Dropping a proposed stop keeps the original comma and its meaning.
        if position - previous >= 40 and request['end'] - position >= 20:
            positions.add(position)
            previous = position
        if len(positions) == 8:
            break
    if any(text[i] not in '，,' for i in positions):
        return text, 0
    # One-for-one punctuation edits preserve every index, word and quote.
    return ''.join('。' if i in positions else char for i, char in enumerate(text)), len(positions)


def _protected(text):
    return protected_spans(text)


def dictation_chunks(text):
    protected = _protected(text)
    # ASR often leaves ASCII question marks between otherwise unpunctuated
    # Chinese questions. Process each complete sentence independently: a
    # copied short question must not make the unfinished tail look complete.
    sentences = []
    start = 0
    for match in re.finditer(r"[。！？!?](?:[」』”])?", text):
        end = match.end()
        if any(a < end < b for a, b in protected):
            continue
        sentences.append(text[start:end])
        start = end
    if sentences and start < len(text):
        sentences.append(text[start:])
    if len(sentences) > 1:
        return [chunk for sentence in sentences for chunk in _cue_chunks(sentence)]
    return _cue_chunks(text)


def _cue_chunks(text):
    if len(text) <= 160:
        return [text] if text else []
    protected = _protected(text)
    offsets = {m.start() for m in re.finditer(r"然後|最後|另外|再來|但是|所以|而且|接著|至於|不然|比如|例如|總之", text)}
    offsets.update(m.end() for m in re.finditer(r"[。！？；]", text))
    # Keep ordinary ordinal nouns (第二次/第二季/第三方) out of the
    # chunking heuristic; numbered prose with punctuation is unambiguous.
    offsets.update(m.start() for m in re.finditer(r"第[一二三四五六七八九](?:點|項|件事)?[，、：:]", text))
    result, start = [], 0
    for end in sorted(offsets):
        if end - start < 45 or len(text) - end < 25:
            continue
        if any(a < end < b for a, b in protected):
            continue
        result.append(text[start:end])
        start = end
    if start < len(text):
        result.append(text[start:])
    # Preserve the original bounded fallback for stretches without cues.
    # Protected passages are kept intact instead of splitting a quoted prompt.
    return [chunk for part in result for chunk in
            ([part] if protected_spans(part) else punctuation_chunks(part, limit=160 if re.search('[，,；;]', part) else 480))]


def layout_paragraphs(text):
    """Insert only blank lines at complete sentences in long plain prose."""
    # Preserve existing layout. Recognize an explicitly spoken ordered list
    # before the length gate; short instructions also benefit from line breaks.
    if '\n' in text:
        return text
    protected = _protected(text)
    items = [m for m in re.finditer(r'(^|[。！？；;])\s*(第([一二三四五六七八九])(?:點|項)?[，、：:])', text)
             if not any(a <= m.start(2) < b for a, b in protected)]
    if len(items) >= 2 and [m[3] for m in items] == list('一二三四五六七八九')[:len(items)]:
        for item in reversed(items[1:]):
            offset = item.start(2)
            text = text[:offset].rstrip() + '\n\n' + text[offset:]
        return text
    if len(text) < 100:
        return text
    cuts, start = [], 0
    for match in re.finditer(r'[。！？!?](?:[」』”])?', text):
        end = match.end()
        if any(a < end < b for a, b in protected):
            continue
        # A sentence boundary makes a break safe without claiming to infer
        # topic identity. Avoid turning short messages into one-line lists.
        if end - start >= (55 if len(text) < 180 else 80) and len(text) - end >= 25:
            cuts.append(end)
            start = end
    for offset in reversed(cuts):
        text = text[:offset] + '\n\n' + text[offset:]
    return text
