"""Build the bundled search index from an unmodified Open English Wordnet dump."""

from __future__ import annotations

import argparse
from collections import defaultdict
import gzip
import hashlib
import json
from pathlib import Path
import xml.etree.ElementTree as ET
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo
from zlib import crc32

SOURCE_SHA256 = "9ca6d1dcb75f822fdd66617f7d9da48142ace38dd544d6ad5e2feca1674ad3fe"
DEFAULT_INDEX = Path(__file__).resolve().parents[1] / "translate_logic" / "oewn.lex"
# Keep the most specific visual connections before general categories.
RELATIONS = (
    "similar",
    "mero_part",
    "holo_part",
    "mero_substance",
    "holo_substance",
    "entails",
    "causes",
    "also",
    "hypernym",
    "hyponym",
    "attribute",
    "domain_topic",
)


def add_blocks(archive: ZipFile, table: str, values: dict[str, list[object]]) -> None:
    blocks: dict[int, dict[str, list[object]]] = defaultdict(dict)
    for key, value in values.items():
        blocks[crc32(key.encode()) % 512][key] = value
    for number, block in sorted(blocks.items()):
        data = json.dumps(
            block, sort_keys=True, ensure_ascii=False, separators=(",", ":")
        )
        entry = ZipInfo(f"{table}/{number}", date_time=(2025, 1, 1, 0, 0, 0))
        entry.create_system = 3
        entry.external_attr = 0o644 << 16
        archive.writestr(entry, data, compress_type=ZIP_DEFLATED, compresslevel=9)


def build(source: Path, destination: Path) -> None:
    with source.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != SOURCE_SHA256:
            raise ValueError("Expected the pinned Open English Wordnet 2025 archive")
    terms: dict[str, list[object]] = {}
    labels: dict[str, str] = {}
    senses: dict[str, list[object]] = {}
    with gzip.open(source, "rb") as xml:
        for _, element in ET.iterparse(xml):
            if element.tag == "LexicalEntry":
                lemma = element.find("Lemma")
                if lemma is None:
                    raise ValueError("Missing lemma")
                word = lemma.attrib["writtenForm"]
                labels[element.attrib["id"]] = word
                pronunciation = lemma.findtext("Pronunciation") or ""
                identifiers = [v.attrib["synset"][5:] for v in element.findall("Sense")]
                entry = [lemma.attrib["partOfSpeech"], pronunciation, identifiers]
                for form in [
                    word,
                    *(v.attrib["writtenForm"] for v in element.findall("Form")),
                ]:
                    terms.setdefault(form.casefold(), []).append(entry)
                element.clear()
            elif element.tag == "Synset":
                key = element.attrib["id"][5:]
                words = [labels[x] for x in element.attrib["members"].split()]
                links: dict[str, list[str]] = defaultdict(list)
                for rel in element.findall("SynsetRelation"):
                    links[rel.attrib["relType"]].append(rel.attrib["target"][5:])
                related = [k for relation in RELATIONS for k in links[relation][:4]]
                senses[key] = [words, element.findtext("Definition", ""), related[:10]]
                element.clear()
    if len(terms) < 130_000 or len(senses) != 107_519:
        raise ValueError("Unexpectedly small dictionary")
    with ZipFile(destination, "w") as archive:
        add_blocks(archive, "words", terms)
        add_blocks(archive, "senses", senses)
    print(
        f"{len(terms)} forms, {len(senses)} senses, {destination.stat().st_size} bytes"
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("--out", type=Path, default=DEFAULT_INDEX)
    args = parser.parse_args()
    build(args.source, args.out)
