"""Everyday English words that must not be mistaken for a name.

Shared by automatic edit learning (a correction *from* one of these words is
ambiguous, e.g. cloud -> Claude) and the vocabulary harvest script (a
capitalised everyday word at the start of a sentence is not a product name).
Standard library only; the MCP server imports automatic_edits.
"""

COMMON_ENGLISH_WORDS = frozenset('''
a about above across act action add after again against age ago agree ahead air all allow almost alone along already
also although always am among an and another answer any anyone anything app apps are area around as ask at auto away
back bad base be because become been before begin being below best better between big bit book both bot bots box
bring build business but buy by call can cannot car card care case cause change check child choose city class clean
clear close cloud code cold come common company complete content control cool copy cost could course cover create
cut data day deal deep design detail did different do does doing done door down draft draw drive during each early easy
edit else email end enough even event ever every example face fact fail fall family far fast feel few field file
fill final find fine first fix flow follow food for form free friend from front full fun game get give go goal
going gone good got great green group grow growth guide had half hand happen happy hard has have he head hear
help her here high him his hold home hope hot hour house how however i idea if image important in include info
input into is issue it item its just keep key kind know large last late later lead learn least leave left less let
level life light like line link list little live load local long look lose lot love low main make man many map mark
market may me mean meet meeting member mind miss mode model money more most move much must my name near need never
new news next nice night no none not note nothing now number of off offer office often ok okay old on once one only
open or order other our out over own page paper part pass past pay people per person phone pick place plan play
please plus point post power press price print problem process product project pull put question quick quite rate
read ready real really reason record red report rest result return review right road room round rule run safe
same save say search second see seem self sell send service set share she short should show side sign simple
since site size small so some something soon sort sound space speak special start state stay step still stop store
story study style such sure system table take talk task team tell term test text than thank thanks that the
their them then there these they thing think this those though three through time to today together too tool
top total touch toward track true try turn two type under understand until up update us use used user very
video view voice wait walk want was watch water way we web week well were what when where which while white who
whole why will win with without word work world would write wrong yeah year yes yet you your
monday tuesday wednesday thursday friday saturday sunday january february march april june july august
september october november december
'''.split())


# ---- macOS 內建英文字典（/usr/share/dict）：一般字與常見人名 ----
from functools import lru_cache
from pathlib import Path

SYSTEM_DICTIONARIES = (Path('/usr/share/dict/words'), Path('/usr/share/dict/propernames'))


@lru_cache(maxsize=1)
def _system_words():
    """Every entry, casefolded; None when no system dictionary can be read."""
    words, readable = set(), False
    for path in SYSTEM_DICTIONARIES:
        try:
            with open(path, encoding='utf-8', errors='ignore') as handle:
                words.update(line.strip().casefold() for line in handle if line.strip())
            readable = True
        except OSError:
            continue
    return frozenset(words) if readable else None


def dictionary_word(word):
    """An ordinary English word or a common given name (apple, Tom, canvas, windows).

    Case-insensitive, with simple plural forms. Without a readable system
    dictionary this errs on the strict side: any short all-letter word counts.
    """
    lower = word.casefold()
    if not lower.isalpha():
        return False
    if lower in COMMON_ENGLISH_WORDS:
        return True
    words = _system_words()
    if words is None:
        return len(lower) <= 8
    forms = {lower}
    for ending, replacement in (('s', ''), ('es', ''), ('ies', 'y')):
        if lower.endswith(ending) and len(lower) > len(ending) + 1:
            forms.add(lower[:-len(ending)] + replacement)
    return bool(forms & words)
