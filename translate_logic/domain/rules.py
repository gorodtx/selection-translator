from __future__ import annotations

from unicodedata import category, name, normalize
from urllib.parse import quote

from translate_logic.domain.models import ExampleLimit, QueryLimit


def normalize_whitespace(value: str) -> str:
    return " ".join(value.split())


def normalize_text(value: str) -> str:
    collapsed = normalize_whitespace(value)
    if len(collapsed) > QueryLimit.MAX_CHARS.value:
        collapsed = collapsed[: QueryLimit.MAX_CHARS.value].rstrip()
    return collapsed


def normalize_lookup_text(value: str) -> str:
    normalized = normalize("NFC", normalize_text(value))
    cleaned: list[str] = []
    after_latin_letter = False
    for character in normalized:
        if character.isalpha() and (
            character.isascii() or name(character, "").startswith("LATIN ")
        ):
            cleaned.append(character)
            after_latin_letter = True
        elif after_latin_letter and category(character).startswith("M"):
            cleaned.append(character)
        else:
            cleaned.append(character if character in "'-" else " ")
            after_latin_letter = False
    return normalize_whitespace("".join(cleaned))


def count_words(value: str) -> int:
    normalized = normalize_whitespace(value)
    if not normalized:
        return 0
    return len(normalized.split())


def to_cambridge_slug(value: str) -> str:
    normalized = normalize_text(value).lower()
    slug = normalized.replace(" ", "-")
    return quote(slug)


def is_example_candidate(text: str) -> bool:
    if not text:
        return False
    return count_words(text) >= ExampleLimit.MIN_WORDS.value
