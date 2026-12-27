from __future__ import annotations

import asyncio
from concurrent.futures import ThreadPoolExecutor
import importlib
from pathlib import Path
import re
from typing import Protocol, cast


class ModelBusyError(Exception):
    pass


class Tokenizer(Protocol):
    def encode(self, text: str, *, out_type: type[str]) -> list[str]: ...

    def decode(self, tokens: list[str]) -> str: ...


class Hypothesis(Protocol):
    @property
    def hypotheses(self) -> list[list[str]]: ...


class Runtime(Protocol):
    def translate_batch(
        self,
        source: list[list[str]],
        *,
        beam_size: int,
        max_decoding_length: int,
        replace_unknowns: bool,
    ) -> list[Hypothesis]: ...


# OPUS-MT can silently drop later sentences when given a paragraph as one
# sequence. Keep ambiguous boundaries (titles, initials, ellipses) together.
_BOUNDARY = re.compile(r"(?<=[.!?])\s+(?=[A-Z])")
_ABBREVIATION = re.compile(
    r"(?:\b(?:mr|mrs|ms|dr|prof|sr|jr|st|vs|etc|fig|no|inc|ltd)|\b[a-z]|\.)\.$",
    re.IGNORECASE,
)


def _sentences(text: str) -> list[str]:
    parts: list[str] = []
    start = 0
    for boundary in _BOUNDARY.finditer(text):
        sentence = text[start : boundary.start()]
        if _ABBREVIATION.search(sentence):
            continue
        parts.append(sentence)
        start = boundary.end()
    parts.append(text[start:])
    return parts


class OfflineTranslator:
    """One bounded CPU inference at a time, including after HTTP cancellation.

    CTranslate2/SentencePiece are untyped native extensions. Narrow protocols
    describe only the verified API used here; their objects never enter DTOs.
    """

    def __init__(self, path: Path) -> None:
        self.path = path
        self._runtime: Runtime | None = None
        self._source: Tokenizer | None = None
        self._target: Tokenizer | None = None
        self._executor = ThreadPoolExecutor(
            max_workers=1, thread_name_prefix="demo-model"
        )
        self._pending: asyncio.Future[str] | None = None

    @property
    def available(self) -> bool:
        return all(
            (self.path / name).is_file()
            for name in ("model.bin", "config.json", "source.spm", "target.spm")
        )

    async def translate(self, text: str) -> str:
        if self._pending is not None and not self._pending.done():
            raise ModelBusyError
        self._pending = asyncio.get_running_loop().run_in_executor(
            self._executor, self._infer, text
        )
        # HTTP deadlines do not cancel the native worker or permit a new queue.
        return await asyncio.shield(self._pending)

    def _infer(self, text: str) -> str:
        if self._runtime is None:
            ct2 = importlib.import_module("ctranslate2")
            spm = importlib.import_module("sentencepiece")
            runtime = cast(
                Runtime,
                ct2.Translator(
                    str(self.path),
                    device="cpu",
                    compute_type="int8",
                    inter_threads=1,
                    intra_threads=1,
                    max_queued_batches=1,
                ),
            )
            self._source = cast(
                Tokenizer,
                spm.SentencePieceProcessor(model_file=str(self.path / "source.spm")),
            )
            self._target = cast(
                Tokenizer,
                spm.SentencePieceProcessor(model_file=str(self.path / "target.spm")),
            )
            self._runtime = runtime
        assert self._source is not None and self._target is not None
        tokens = [self._source.encode(part, out_type=str) for part in _sentences(text)]
        result = self._runtime.translate_batch(
            tokens, beam_size=1, max_decoding_length=128, replace_unknowns=True
        )
        if len(result) != len(tokens):
            raise RuntimeError("Incomplete translation batch")
        translations: list[str] = []
        for item in result:
            if not item.hypotheses or not item.hypotheses[0]:
                raise RuntimeError("Missing translation hypothesis")
            translated = self._target.decode(item.hypotheses[0]).strip()
            if not translated:
                raise RuntimeError("Empty sentence translation")
            translations.append(translated)
        return " ".join(translations)

    def close(self) -> None:
        self._executor.shutdown(wait=False, cancel_futures=True)
