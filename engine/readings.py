"""Mandarin readings and word boundaries from macOS system services (CoreFoundation).

Standard library only (ctypes); no network, no extra package. Used to tell a
misheard word (克制化 / 客製化, both "ke zhi hua") from a different word
(聲韻 / 音律). When the system service is unavailable, readings() returns None
and callers must fall back to stricter rules.
"""
import ctypes
import ctypes.util
from functools import lru_cache
import re
import sys

_HAN = re.compile(r'[一-鿿]+')


class _CFRange(ctypes.Structure):
    _fields_ = [('location', ctypes.c_long), ('length', ctypes.c_long)]


@lru_cache(maxsize=1)
def _foundation():
    if sys.platform != 'darwin':
        return None
    try:
        cf = ctypes.CDLL(ctypes.util.find_library('CoreFoundation'))
        cf.CFStringCreateWithCharacters.restype = ctypes.c_void_p
        cf.CFStringCreateWithCharacters.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long]
        cf.CFStringCreateMutableCopy.restype = ctypes.c_void_p
        cf.CFStringCreateMutableCopy.argtypes = [ctypes.c_void_p, ctypes.c_long, ctypes.c_void_p]
        cf.CFStringTransform.restype = ctypes.c_bool
        cf.CFStringTransform.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_bool]
        cf.CFStringGetLength.restype = ctypes.c_long
        cf.CFStringGetLength.argtypes = [ctypes.c_void_p]
        cf.CFStringGetCharacters.restype = None
        cf.CFStringGetCharacters.argtypes = [ctypes.c_void_p, _CFRange, ctypes.c_char_p]
        cf.CFRelease.restype = None
        cf.CFRelease.argtypes = [ctypes.c_void_p]
        cf.CFStringCreateWithCString.restype = ctypes.c_void_p
        cf.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        cf.CFLocaleCreate.restype = ctypes.c_void_p
        cf.CFLocaleCreate.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        cf.CFStringTokenizerCreate.restype = ctypes.c_void_p
        cf.CFStringTokenizerCreate.argtypes = [ctypes.c_void_p, ctypes.c_void_p, _CFRange, ctypes.c_ulong, ctypes.c_void_p]
        cf.CFStringTokenizerAdvanceToNextToken.restype = ctypes.c_ulong
        cf.CFStringTokenizerAdvanceToNextToken.argtypes = [ctypes.c_void_p]
        cf.CFStringTokenizerGetCurrentTokenRange.restype = _CFRange
        cf.CFStringTokenizerGetCurrentTokenRange.argtypes = [ctypes.c_void_p]
        mandarin = ctypes.c_void_p.in_dll(cf, 'kCFStringTransformMandarinLatin')
        strip = ctypes.c_void_p.in_dll(cf, 'kCFStringTransformStripDiacritics')
        name = cf.CFStringCreateWithCString(None, b'zh_TW', 0x08000100)  # UTF-8
        locale = cf.CFLocaleCreate(None, name) if name else None
        if name:
            cf.CFRelease(name)
        return cf, mandarin, strip, locale
    except (OSError, AttributeError, ValueError, TypeError):
        return None


@lru_cache(maxsize=4096)
def readings(word):
    """One toneless syllable per Han character, or None if not available."""
    if not isinstance(word, str) or not _HAN.fullmatch(word):
        return None
    loaded = _foundation()
    if not loaded:
        return None
    cf, mandarin, strip, _ = loaded
    data = word.encode('utf-16-le')
    base = cf.CFStringCreateWithCharacters(None, data, len(data)//2)
    if not base:
        return None
    mutable = cf.CFStringCreateMutableCopy(None, 0, base)
    cf.CFRelease(base)
    if not mutable:
        return None
    try:
        if not cf.CFStringTransform(mutable, None, mandarin, False):
            return None
        cf.CFStringTransform(mutable, None, strip, False)
        length = cf.CFStringGetLength(mutable)
        buffer = ctypes.create_string_buffer(length*2 + 2)
        cf.CFStringGetCharacters(mutable, _CFRange(0, length), buffer)
        text = buffer.raw[:length*2].decode('utf-16-le')
    finally:
        cf.CFRelease(mutable)
    syllables = text.split()
    if len(syllables) != len(word) or not all(re.fullmatch(r'[a-z]+', value) for value in syllables):
        return None
    return tuple(syllables)


@lru_cache(maxsize=4096)
def is_word(word):
    """True when the system word segmenter keeps the Han string as one word
    (材質, 痊癒, 克制); False when it splits it (客製, 彩子); None if unavailable."""
    if not isinstance(word, str) or not _HAN.fullmatch(word) or len(word) < 2:
        return None
    loaded = _foundation()
    if not loaded or not loaded[3]:
        return None
    cf, _, _, locale = loaded
    data = word.encode('utf-16-le')
    length = len(data)//2
    text = cf.CFStringCreateWithCharacters(None, data, length)
    if not text:
        return None
    tokenizer = cf.CFStringTokenizerCreate(None, text, _CFRange(0, length), 0, locale)  # unit: word
    try:
        if not tokenizer or not cf.CFStringTokenizerAdvanceToNextToken(tokenizer):
            return None
        found = cf.CFStringTokenizerGetCurrentTokenRange(tokenizer)
        return found.location == 0 and found.length == length
    finally:
        if tokenizer:
            cf.CFRelease(tokenizer)
        cf.CFRelease(text)


@lru_cache(maxsize=64)
def word_boundaries(text):
    """Offsets (Python string indices) where the system segmenter puts a word
    edge, as a frozenset; None when the service is unavailable."""
    if not isinstance(text, str) or not text or len(text) > 20000:
        return None
    loaded = _foundation()
    if not loaded or not loaded[3]:
        return None
    cf, _, _, locale = loaded
    data = text.encode('utf-16-le')
    length = len(data)//2
    # UTF-16 offset → Python index (characters outside the BMP take two units).
    python_index, unit = {}, 0
    for index, char in enumerate(text):
        python_index[unit] = index
        unit += 2 if ord(char) > 0xFFFF else 1
    python_index[unit] = len(text)
    string = cf.CFStringCreateWithCharacters(None, data, length)
    if not string:
        return None
    tokenizer = cf.CFStringTokenizerCreate(None, string, _CFRange(0, length), 0, locale)
    edges = {0, len(text)}
    try:
        if not tokenizer:
            return None
        while cf.CFStringTokenizerAdvanceToNextToken(tokenizer):
            found = cf.CFStringTokenizerGetCurrentTokenRange(tokenizer)
            for offset in (found.location, found.location + found.length):
                if offset in python_index:
                    edges.add(python_index[offset])
    finally:
        if tokenizer:
            cf.CFRelease(tokenizer)
        cf.CFRelease(string)
    return frozenset(edges)


def _near(syllable):
    """Sounds commonly merged in Taiwan Mandarin: zh/z, ch/c, sh/s, -ng/-n."""
    syllable = re.sub(r'^([zcs])h', r'\1', syllable)
    return re.sub(r'ng$', 'n', syllable)


def sounds_alike(old, new):
    """True/False when both readings are known; None when they are not."""
    if len(old) != len(new):
        return False
    first, second = readings(old), readings(new)
    if first is None or second is None:
        return None
    return all(_near(a) == _near(b) for a, b in zip(first, second))
