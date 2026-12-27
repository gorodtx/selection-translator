"""Offline, sense-aware terms for picture search. No translation or network I/O."""

from __future__ import annotations

from collections.abc import Iterable
from difflib import SequenceMatcher
from functools import lru_cache
import json
from pathlib import Path
import re
from typing import NamedTuple, TypedDict, cast
from zipfile import BadZipFile, ZipFile
from zlib import crc32


class Suggestions(TypedDict):
    synonyms: list[str]
    related: list[str]
    sounds: list[str]
    actions: list[str]


_INDEX = Path(__file__).with_name("oewn.lex")
_POS = {
    "noun": "n",
    "существительное": "n",
    "сущ": "n",
    "verb": "v",
    "глагол": "v",
    "гл": "v",
    "phrasal verb": "v",
    "adjective": "a",
    "adj": "a",
    "прилагательное": "a",
    "прил": "a",
    "adverb": "r",
    "adv": "r",
    "наречие": "r",
    "s": "a",
}
_IRREGULAR = {
    "mice": "mouse",
    "geese": "goose",
    "teeth": "tooth",
    "feet": "foot",
    "women": "woman",
    "men": "man",
    "children": "child",
    "went": "go",
    "ran": "run",
    "saw": "see",
    "bought": "buy",
    "took": "take",
    "gone": "go",
}
# Short bilingual anchors help match Russian glosses to English definitions.
# They are evidence for ranking, never returned as Wordnet synonyms.
_ANCHORS = {
    "берег": "sloping waterside riverbank water",
    "банк": "financial deposits",
    "кредит": "financial loan",
    "склон": "slope hill",
    "копилк": "coin money slot",
    "летуч": "nocturnal mammal wing",
    "мыш": "rodent mouselike mammal",
    "бит": "club hitting ball",
    "бейсбол": "baseball hitting club",
    "сверл": "drill hole",
    "луж": "rainwater standing water",
    "бассейн": "swimming pool",
    "журавл": "wading bird",
    "кран": "lifting lifts heavy",
    "гус": "migratory bird",
    "гусь": "migratory bird",
    "птиц": "bird wings",
    "утк": "bird aquatic duck",
    "медвед": "carnivorous mammal",
    "терп": "tolerate endure",
    "носить": "carry wear",
    "книг": "written work pages",
    "заброни": "reserve arrange",
    "брониров": "reserve arrange",
    "брон": "reserve",
    "заказ": "reserve",
    "печат": "stamp seal impression",
    "тюлен": "marine mammal",
    "замок": "castle lock",
    "пружин": "elastic coil device",
    "весн": "season growth",
    "родник": "water source",
    "ключ": "lock device",
    "спич": "lighter fire",
    "матч": "contest game",
    "лай": "dog sound",
    "лаять": "dog bark",
    "кора": "tree covering woody",
    "лист": "plant tree leaf",
    "бумаг": "paper sheet",
    "перо": "feather bird",
    "лёгк": "weight little",
    "легк": "weight little",
    "свет": "radiation illumination",
    "ламп": "lamp illumination",
    "ток": "electricity electric flow",
    "течен": "water flow",
    "ручк": "writing instrument",
    "обруч": "marriage ring",
    "кольц": "circle jewelry",
    "бежать": "speed feet",
    "бег": "race foot speed",
    "управл": "direct operate control",
    "смотр": "perceive direct attention",
    "взгляд": "appearance glance",
    "свинец": "toxic metal metallic",
    "вести": "take somebody guide direct",
    "летать": "air wings",
    "мух": "winged insects flight",
    "запис": "record information",
    "обяз": "duty responsibility required",
    "подуш": "cushion head",
    "собак": "canis animal",
    "кос": "hair braid",
    "рыб": "fish",
    "неловк": "grace skill social uncomfortable",
    "неохот": "disinclined eager",
    "счаст": "joy happiness",
    "часы": "timepiece clock wristwatch portable",
    "час": "time hours",
    "стол": "furniture surface",
    "таблиц": "tabular rows columns",
    "окн": "window opening",
    "поезд": "railroad cars",
    "тренир": "exercise develop",
    "дата": "calendar day",
    "свидан": "appointment romantic",
    "финик": "fruit palm",
    "видеть": "perceive sight",
    "самол": "aircraft wing airplane",
    "компьютер": "electronic device hand",
    "наблюд": "look attentively observe",
    "поклонник": "devotee follower",
    "вентилятор": "device air",
    "письм": "written message",
    "букв": "character alphabet",
    "апельсин": "citrus fruit round",
    "оранжев": "color",
    "скамейк": "bench seat",
    "махать": "signal hand",
    "лететь": "travel air",
    "чашк": "drinking cup",
    "растен": "plant living",
    "завод": "industrial factory",
    "скры": "conceal hide",
    "лицо": "human head",
    "порт": "harbor",
    "суд": "court justice",
    "облако": "atmosphere vapor",
    "ночь": "darkness night",
    "доска": "wood board",
    "лес": "trees forest",
    "клетк": "biology living organism",
    "лук": "arrows weapon onion",
    "бант": "knot ribbon",
    "линейк": "measuring stick",
    "правител": "rules commands",
    "ладон": "surface hand",
    "пальм": "plant trunk palm",
}
# The synset may contain only the headword. Supply everyday equivalents
# tied to that meaning, never a union of unrelated senses.
_EQUIVALENTS = {
    "09236472-n": ["riverbank", "riverside"],
    "08437235-n": ["financial institution"],
    "02809564-n": ["baseball bat"],
    "03944520-n": ["headrest", "cushion"],
    "01151786-a": ["joyful", "glad"],
    "01297005-s": ["unwilling", "disinclined"],
    "00815538-s": ["unwilling", "hesitant"],
    "00979699-a": ["quick", "rapid"],
    "01364779-a": ["unhappy", "sorrowful"],
    "00219320-a": ["lovely", "attractive"],
    "01930264-v": ["sprint", "dash"],
    "03549540-n": ["home", "dwelling"],
    "06422547-n": ["volume"],
    "09420482-n": ["pool of water"],
}
# Imageable memory hooks. The source of a hook is the selected sense, not a second
# translation of the headword. Order is the suggested scene order.
_SCENES = {
    "02086723-n": (["puppy", "leash", "doghouse"], ["dog catching a frisbee"]),
    "06422547-n": (
        ["open book", "library", "bookshelf"],
        ["pages flying out of a book"],
    ),
    "02015503-n": (["crane bird", "marsh"], ["crane standing in water"]),
    "03131358-n": (["tower crane", "construction site"], ["crane lifting a car"]),
    "03799022-n": (["computer mouse", "keyboard"], ["dragging an icon"]),
    "02332897-n": (["field mouse", "cheese"], ["mouse eating cheese"]),
    "03005231-n": (["wooden chair", "seat"], ["balancing on a chair"]),
    "01151786-a": (["smiling face", "laughter"], ["jumping for joy"]),
    "02503969-v": (["hotel reception", "tickets"], ["booking a hotel room"]),
    "02134989-v": (["eyes", "binoculars"], ["onion with eyes"]),
    "01930264-v": (["running shoes", "track"], ["runner crossing finish line"]),
    "09236472-n": (["riverbank", "river shore", "water"], ["waves breaking on shore"]),
    "08437235-n": (["bank vault", "cash", "coins"], ["coins spilling from a vault"]),
    "02141851-n": (["flying bat", "cave", "wings"], ["bat hanging upside down"]),
    "02809564-n": (["baseball bat", "baseball glove"], ["hitting a baseball"]),
    "01858313-n": (["white goose", "feather", "pond"], ["goose drinking coffee"]),
    "03944520-n": (
        ["bed", "feathers", "bedroom"],
        ["saw cutting a pillow", "pillow fight"],
    ),
    "09420482-n": (["rain puddle", "boots", "rain"], ["boots splashing in a puddle"]),
    "02078848-n": (["harbor seal", "seal pup"], ["seal balancing a ball"]),
    "04166119-n": (["wax seal", "stamp"], ["pressing a stamp into wax"]),
    "02192818-n": (["housefly", "insect wings"], ["fly on a window"]),
    "01944262-v": (["flying bird", "airplane"], ["bird flying above clouds"]),
    "04563183-n": (["wristwatch", "clock face"], ["watch ticking on a wrist"]),
    "02154940-v": (["binoculars", "eyes"], ["watching birds"]),
    "07391221-n": (["barking dog", "dog teeth"], ["dog barking at a postman"]),
    "13183195-n": (["tree bark", "tree trunk"], ["peeling bark from a tree"]),
    "01189951-a": (["feather", "balloon"], ["feather on a scale"]),
    "11494354-n": (["sunbeam", "light rays"], ["sunlight through a window"]),
    "03733928-n": (["matchstick", "matchbox"], ["lighting a match"]),
    "07485811-n": (["football match", "stadium"], ["goalkeeper saving a goal"]),
    "15261841-n": (["spring blossom", "tulips"], ["flowers pushing through snow"]),
    "04295410-n": (["metal coil", "spring toy"], ["slinky on stairs"]),
    "09466357-n": (["water spring", "stream"], ["water bubbling from rocks"]),
    "02882960-n": (["bow and arrow", "archer"], ["archer shooting an arrow"]),
    "02883431-n": (["ribbon bow", "shoelace"], ["tying a bow on a gift"]),
    "00294760-n": (["runner", "sneakers"], ["running a marathon"]),
    "08401740-n": (["romantic dinner", "roses"], ["couple sharing ice cream"]),
    "07781049-n": (["date fruit", "palm tree"], ["picking dates"]),
    "00017402-n": (["potted plant", "leaves"], ["watering a plant"]),
    "03963198-n": (["factory", "assembly line"], ["assembling cars"]),
}
_ABSTRACT = {
    "reluctant": ["dog resisting leash", "child refusing vegetables"],
    "awkward": ["awkward handshake", "waiter dropping a tray"],
    "nevertheless": ["flower growing through concrete", "walking against strong wind"],
    "inevitable": ["falling dominoes", "hourglass running out"],
    "obligation": ["signing a contract", "heavy chain around ankle"],
}
_HOOKS = {
    "pillow": "пила",
    "puddle": "падал",
    "look": "лук",
    "commodity": "комод",
    "onion": "он и он",
    "knight": "найти",
    "goose": "гусь",
}
_OBJECTS = """
арбуз арка ангел банан бант банка бар барс батон белка билет бита блин блок боб бокс
ботинок бочка бык ванна ваза велосипед веер виноград вилка вода волк врач глаз гора
гриб гусь дверь диван дом душ дым джин жук жираф заяц замок зонт зуб игла икра каша
ключ камень капля карта каток кекс кепка кит коза колесо колокол комод конь кора
корона кот кошка кофе кран крест круг кукла кулак куст лак лампа лев лес лиса лодка
ложка лось лук луна мак мандарин машина медведь мел мёд меч мина миска мост мяч мышь
мыло нож нос нота облако окно оса палка парк парус перо печь пила пират пирог пицца
плита поезд пол поле порт почта рак рама река рис роза рот рыба сад сак салат свет
сеть слон снег собака сок соль стена стол стул суп сыр таз такси торт туча утка утюг
фара флаг фонарь хлеб хвост цветок чай чайник часы чашка шар шкаф шляпа шуба щит
яблоко яйцо якорь ёж ёлка юла
""".split()
_IPA = str.maketrans(
    {
        "i": "и",
        "ɪ": "и",
        "ɛ": "е",
        "e": "е",
        "æ": "э",
        "ʌ": "а",
        "ə": "а",
        "ɜ": "е",
        "ɑ": "а",
        "a": "а",
        "ɒ": "о",
        "ɔ": "о",
        "o": "о",
        "ʊ": "у",
        "u": "у",
        "p": "п",
        "b": "б",
        "f": "ф",
        "v": "в",
        "θ": "с",
        "ð": "з",
        "t": "т",
        "d": "д",
        "s": "с",
        "z": "з",
        "ʃ": "ш",
        "ʒ": "ж",
        "k": "к",
        "ɡ": "г",
        "g": "г",
        "h": "х",
        "m": "м",
        "n": "н",
        "ŋ": "н",
        "l": "л",
        "r": "р",
        "ɹ": "р",
        "j": "й",
        "w": "в",
        "y": "и",
        "c": "к",
    }
)


class _Sense(NamedTuple):
    members: list[str]
    definition: str
    related: list[str]


@lru_cache(maxsize=1)
def _archive() -> ZipFile:
    return ZipFile(_INDEX)


@lru_cache(maxsize=24)
def _block(table: str, bucket: int) -> dict[str, list[object]]:
    # All keys are generated by scripts/build_memory_lexicon.py. No user paths.
    raw = _archive().read(f"{table}/{bucket}")
    return cast(dict[str, list[object]], json.loads(raw))


def _get(table: str, key: str) -> list[object]:
    return _block(table, crc32(key.encode()) % 512).get(key, [])


def _forms(word: str) -> Iterable[str]:
    yield word
    if word in _IRREGULAR:
        yield _IRREGULAR[word]
    for ending, replacement in (
        ("ies", "y"),
        ("es", ""),
        ("s", ""),
        ("ing", ""),
        ("ing", "e"),
        ("ed", ""),
        ("ed", "e"),
    ):
        if word.endswith(ending) and len(word) > len(ending) + 1:
            stem = word.removesuffix(ending)
            yield stem + replacement
            if len(stem) > 2 and stem[-1] == stem[-2]:
                yield stem[:-1]


def _pick(word: str, gloss: str, pos: str) -> tuple[str, str, str, _Sense] | None:
    tokens = set(re.findall(r"[a-z]{3,}", gloss)).difference(
        {"the", "with", "and", "from", "for", "that", "into", "used", "this", word}
    )
    gloss_words = re.findall(r"[а-яё]+", gloss)
    for part, terms in _ANCHORS.items():
        if any(token.startswith(part) for token in gloss_words):
            tokens.update(terms.split())
    tag = _POS.get(pos, pos)
    choice = None
    best = -1
    for form in _forms(word):
        entries = cast(list[tuple[str, str, list[str]]], _get("words", form))
        for category, ipa, keys in entries:
            if tag in {"n", "v", "a", "r"} and tag != category:
                continue
            for key in keys:
                data = _get("senses", key)
                if not data:
                    continue
                sense = _Sense(*cast(tuple[list[str], str, list[str]], data))
                aliases = [*_EQUIVALENTS.get(key, []), *_SCENES.get(key, ([], []))[0]]
                text = " ".join([*sense.members, sense.definition, *aliases]).casefold()
                score = 4 * len(tokens.intersection(re.findall(r"[a-z]+", text)))
                # If an example names an object, prefer it to a coincidental
                # occurrence of the same word in a different definition.
                score += 2 * len(tokens.intersection(" ".join(aliases).split()))
                score += int(form in sense.members)
                if score > best:
                    best = score
                    choice = (form, ipa, key, sense)
                if not tokens and score == 1:
                    return choice
        if choice:
            return choice
    return None


def _unique(values: Iterable[str], exclude: Iterable[str]) -> list[str]:
    seen = {word.casefold() for word in exclude}
    result = []
    for value in values:
        if value.casefold() not in seen and len(value) <= 64:
            seen.add(value.casefold())
            result.append(value)
        if len(result) == 8:
            break
    return result


@lru_cache(maxsize=256)
def _sounds(word: str, pronunciation: str) -> tuple[str, ...]:
    # Approximate Russian prompts, never used as pronunciation or search meaning.
    raw = pronunciation or word.replace("sh", "ʃ").replace("ch", "ч").replace("oo", "u")
    target = re.sub("[^а-яё]", "", raw.translate(_IPA))
    result = [_HOOKS[word]] if word in _HOOKS else []
    if len(target) >= 2:
        ranked = sorted(
            (
                (SequenceMatcher(None, target, obj).ratio(), obj)
                for obj in _OBJECTS
                if obj[0] == target[0]
            ),
            reverse=True,
        )
        result.extend(
            obj for score, obj in ranked[:3] if score >= 0.60 and obj not in result
        )
    return tuple(result)


def lookup(word: str, meaning: str = "", pos: str = "") -> Suggestions:
    """Suggest terms for one sense. Safe to use with a missing optional index."""
    word = " ".join(word.casefold().split())[:200]
    hints: Suggestions = {
        "synonyms": [],
        "related": [],
        "sounds": [],
        "actions": [],
    }
    if not word:
        return hints
    try:
        match = _pick(word, meaning.casefold()[:300], pos.casefold().strip(" ."))
        if match:
            lemma, ipa, key, sense = match
            exclude = {word, lemma, meaning}
            hints["synonyms"] = _unique(
                [*_EQUIVALENTS.get(key, []), *sense.members], exclude
            )
            related, actions = _SCENES.get(key, ([], []))
            candidates = list(related)
            for other in sense.related:
                data = _get("senses", other)
                if data:
                    candidates.extend(cast(list[str], data[0])[:2])
            hints["related"] = _unique(
                candidates, [*exclude, *sense.members, *hints["synonyms"]]
            )
            hints["sounds"] = _unique(_sounds(lemma, ipa), exclude)
            hints["actions"] = list(_ABSTRACT.get(lemma, actions))
            if not hints["actions"] and key.endswith("-n") and len(lemma.split()) <= 3:
                hints["actions"] = [f"giant {lemma} in a room", f"floating {lemma}"]
        else:
            hints["sounds"] = _unique(_sounds(word, ""), [meaning])
    except (OSError, BadZipFile, KeyError, ValueError):
        hints["sounds"] = _unique(_sounds(word, ""), [meaning])
    return hints
