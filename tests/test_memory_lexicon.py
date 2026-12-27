"""Contract checks against the actual bundled dictionary, without a network."""

from __future__ import annotations

import asyncio
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from zipfile import ZipFile

import pytest

from translate_logic import memory_lexicon as lexicon
from translate_logic.associations import AssociationEngine


@pytest.mark.parametrize(
    "word,meaning,pos,want,reject",
    [
        ("bank", "берег", "noun", "riverbank", "cash"),
        ("Bank", "банк", "n.", "cash", "riverbank"),
        ("bat", "летучая мышь", "", "flying bat", "baseball bat"),
        ("bat", "бита", "сущ.", "baseball bat", "cave"),
        ("crane", "журавль", "noun", "crane bird", "tower crane"),
        ("crane", "подъёмный кран", "n", "tower crane", "marsh"),
        ("book", "забронировать", "verb", "reserve", "library"),
        ("book", "книга", "noun", "library", "reserve"),
        ("PILLOWS", "подушки", "", "bed", "hotel reception"),
        ("geese", "гуси", "", "pond", "goofball"),
        ("bat", "baseball", "noun", "baseball bat", "at-bat"),
        ("book", "бронировать", "", "reserve", "library"),
        ("seal", "тюлень", "noun", "harbor seal", "wax seal"),
        ("seal", "печать", "noun", "wax seal", "harbor seal"),
        ("bow", "лук", "", "archer", "shoelace"),
        ("bow", "бант", "", "shoelace", "archer"),
        ("watch", "часы", "", "wristwatch", "binoculars"),
        ("watch", "наблюдать", "", "binoculars", "wristwatch"),
        ("fly", "муха", "", "housefly", "airplane"),
        ("spring", "родник", "", "stream", "tulips"),
        ("spring", "пружина", "", "metal coil", "stream"),
        ("spring", "весна", "", "tulips", "metal coil"),
        ("plant", "растение", "", "potted plant", "assembly line"),
        ("plant", "завод", "", "assembly line", "potted plant"),
    ],
)
def test_selected_meaning(
    word: str, meaning: str, pos: str, want: str, reject: str
) -> None:
    result = asyncio.run(AssociationEngine().suggest(word, meaning, pos))
    choices = result["synonyms"] + result["related"]
    assert want in choices and reject not in choices
    assert len({term.lower() for term in choices}) == len(choices)
    assert all(term.strip() and len(term) <= 64 for term in choices)


def test_pronunciation_and_concrete_actions_are_separate_from_synonyms() -> None:
    pillow = lexicon.lookup("pillow", "подушка")
    assert "пила" in pillow["sounds"]
    assert "пила" not in pillow["synonyms"]
    assert "saw cutting a pillow" in pillow["actions"]
    assert "лук" in lexicon.lookup("look", "смотреть")["sounds"]
    assert "dog resisting leash" in lexicon.lookup("reluctant", "неохотный")["actions"]
    assert "automobile" in lexicon.lookup("car", "автомобиль")["synonyms"]


def test_index_lazily_reads_distinct_blocks_and_never_mutates_results() -> None:
    with ZipFile(lexicon._INDEX) as archive:
        assert archive.testzip() is None
        assert len(archive.namelist()) == 1024
    first = lexicon.lookup("goose", "гусь")
    first["related"].clear()
    assert "pond" in lexicon.lookup("goose", "гусь")["related"]
    with ThreadPoolExecutor(4) as pool:
        results = list(
            pool.map(lambda gloss: lexicon.lookup("bank", gloss), ["банк", "берег"] * 8)
        )
    assert all(
        ("cash" in row["related"]) == (index % 2 == 0)
        for index, row in enumerate(results)
    )
    assert lexicon._block.cache_info().currsize <= 24


def test_unknown_and_missing_dictionary(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    assert not any(lexicon.lookup("").values())
    assert not lexicon.lookup("xyzzzunseenword")["synonyms"]
    monkeypatch.setattr(lexicon, "_INDEX", tmp_path / "missing.lex")
    lexicon._archive.cache_clear()
    lexicon._block.cache_clear()
    fallback = lexicon.lookup("pillow", "подушка")
    assert "пила" in fallback["sounds"] and not fallback["synonyms"]
