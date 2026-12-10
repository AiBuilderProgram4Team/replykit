import hashlib
import hmac
import itertools
import json
import re
import unicodedata
from collections.abc import Iterable
from dataclasses import dataclass, field
from pathlib import Path


_ROOT = Path(__file__).resolve().parent
_SEED = "fixtures/synthetic.jsonl"
_HOLDOUT = "fixtures/holdout-v1.jsonl"
_RUBRIC = "rubrics/communication.json"
_FILES = (_SEED, _HOLDOUT, _RUBRIC)
_MAX_BYTES = 128 * 1024
_ID = re.compile(r"[A-Za-z0-9][A-Za-z0-9_-]{0,79}")
_DIGEST = re.compile(r"[0-9a-f]{64}")
_METADATA = {"contact_id", "scenario_id", "language", "tags"}
_HOLDOUT_FIELDS = _METADATA | {"id", "split", "task", "messages", "intent"}
_TASKS = {"reply", "review", "understand", "outcome"}
_SPEAKERS = {"self", "other", "unknown"}
_UNDERSTAND_INTENT = {
    "zh-TW": "整理選定訊息裡可確定的內容，區分推測與未知。",
    "en": "Explain what is supported by the selected messages, separately from inference and uncertainty.",
}


class BenchmarkError(ValueError):
    pass


@dataclass(frozen=True)
class BenchmarkCase:
    case_id: str
    split: str
    contact_id: str
    scenario_id: str
    language: str
    task: str
    tags: tuple[str, ...]
    messages: tuple[tuple[str, str], ...] = field(repr=False)
    intent: str | None = field(repr=False)
    draft: str | None = field(repr=False)

    @property
    def effective_intent(self) -> str | None:
        if self.intent is None and self.task == "understand":
            return _UNDERSTAND_INTENT.get(self.language)
        return self.intent


@dataclass(frozen=True)
class FrozenBenchmark:
    revision: str
    digest: str
    rubric_version: str
    dimensions: tuple[str, ...]
    cases: tuple[BenchmarkCase, ...]


@dataclass(frozen=True)
class JudgeAssignment:
    assignment_id: str
    case_id: str
    left_response_id: str
    right_response_id: str


@dataclass(frozen=True)
class PairAssignment:
    assignment_id: str
    case_id: str
    left_variant: str
    right_variant: str
    pass_index: int
    _left_response_id: str = field(repr=False)
    _right_response_id: str = field(repr=False)

    def for_judge(self) -> JudgeAssignment:
        return JudgeAssignment(self.assignment_id, self.case_id, self._left_response_id, self._right_response_id)


def _read(directory: Path, relative_path: str) -> bytes:
    path = directory / relative_path
    try:
        if path.is_symlink() or not path.resolve().is_relative_to(directory.resolve()) or not path.is_file():
            raise BenchmarkError("benchmark input path is invalid")
        with path.open("rb") as stream:
            content = stream.read(_MAX_BYTES + 1)
    except OSError:
        raise BenchmarkError("benchmark input could not be read") from None
    if not content or len(content) > _MAX_BYTES:
        raise BenchmarkError("benchmark input exceeds bounds")
    return content


def _unique_object(pairs: list[tuple[str, object]]) -> dict:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise BenchmarkError("benchmark JSON contains duplicate keys")
    return result


def _object(data: bytes) -> dict:
    try:
        value = json.loads(data.decode("utf-8"), object_pairs_hook=_unique_object)
    except (UnicodeError, json.JSONDecodeError, RecursionError, ValueError):
        raise BenchmarkError("benchmark JSON is invalid") from None
    if not isinstance(value, dict):
        raise BenchmarkError("benchmark JSON must be an object")
    return value


def _text(value: object, *, limit: int) -> str:
    if isinstance(value, str) and value.strip():
        try:
            if len(value.encode("utf-8")) <= limit:
                return value
        except UnicodeError:
            pass
    raise BenchmarkError("benchmark text is invalid")


def _identifier(value: object) -> str:
    if not isinstance(value, str) or not _ID.fullmatch(value):
        raise BenchmarkError("benchmark identifier is invalid")
    return value


def _case(row: dict, metadata: dict, *, reserved: bool) -> BenchmarkCase:
    if not isinstance(metadata, dict) or set(metadata) != _METADATA:
        raise BenchmarkError("benchmark case metadata is incomplete")
    split = row.get("split")
    if reserved:
        if split != "holdout" or not _HOLDOUT_FIELDS <= row.keys() <= (_HOLDOUT_FIELDS | {"draft"}):
            raise BenchmarkError("reserved input must be an unlabeled holdout case")
    elif split not in ("smoke", "dev"):
        raise BenchmarkError("seed input must be in the smoke or dev partition")

    tags = metadata["tags"]
    if not isinstance(tags, list) or len(tags) > 12:
        raise BenchmarkError("case tags are invalid")
    tags = tuple(_identifier(tag) for tag in tags)
    if len(set(tags)) != len(tags):
        raise BenchmarkError("case tags must be unique")
    language = _identifier(metadata["language"])
    task = _identifier(row.get("task"))
    if language not in ("zh-TW", "en") or task not in _TASKS:
        raise BenchmarkError("case language or task is invalid")

    raw_messages = row.get("messages", [])
    if not isinstance(raw_messages, list) or len(raw_messages) > 32:
        raise BenchmarkError("case messages are invalid")
    messages = []
    for message in raw_messages:
        if not isinstance(message, dict) or message.keys() != {"speaker", "text"}:
            raise BenchmarkError("case message is invalid")
        speaker = _identifier(message["speaker"])
        if speaker not in _SPEAKERS:
            raise BenchmarkError("case message speaker is invalid")
        messages.append((speaker, _text(message["text"], limit=2_048)))

    intent = _text(row["intent"], limit=1_024) if "intent" in row else None
    draft = _text(row["draft"], limit=2_048) if "draft" in row else None
    if reserved and (not messages or not intent or (task == "review" and draft is None)):
        raise BenchmarkError("reserved case is missing its prompt inputs")
    return BenchmarkCase(
        _identifier(row.get("id")), split, _identifier(metadata["contact_id"]), _identifier(metadata["scenario_id"]),
        language, task, tags, tuple(messages), intent, draft,
    )


def load_frozen_benchmark(directory: Path | None = None) -> FrozenBenchmark:
    directory = _ROOT if directory is None else directory
    lock_bytes = _read(directory, "benchmark-lock.json")
    lock = _object(lock_bytes)
    if set(lock) != {"format", "revision", "rubric_version", "files", "seed_metadata"} or type(lock["format"]) is not int or lock["format"] != 1:
        raise BenchmarkError("benchmark lock format is invalid")
    hashes = lock["files"]
    if not isinstance(hashes, dict) or hashes.keys() != set(_FILES):
        raise BenchmarkError("benchmark lock must name the known inputs")
    inputs = {}
    for relative_path in _FILES:
        expected = hashes[relative_path]
        content = _read(directory, relative_path)
        if not isinstance(expected, str) or not _DIGEST.fullmatch(expected) or hashlib.sha256(content).hexdigest() != expected:
            raise BenchmarkError("benchmark input did not match its digest")
        inputs[relative_path] = content

    rubric = _object(inputs[_RUBRIC])
    rubric_version = _text(lock["rubric_version"], limit=128)
    dimensions = rubric.get("dimensions")
    if rubric.get("version") != rubric_version or not isinstance(dimensions, dict) or not dimensions:
        raise BenchmarkError("rubric version or dimensions are invalid")
    dimensions = tuple(_identifier(dimension) for dimension in dimensions)
    seed_rows = tuple(_object(line) for line in inputs[_SEED].splitlines())
    seed_metadata = lock["seed_metadata"]
    if not isinstance(seed_metadata, dict) or seed_metadata.keys() != {_identifier(row.get("id")) for row in seed_rows}:
        raise BenchmarkError("seed metadata must describe exactly the seed cases")
    seed = tuple(_case(row, seed_metadata[row["id"]], reserved=False) for row in seed_rows)
    holdout_rows = tuple(_object(line) for line in inputs[_HOLDOUT].splitlines())
    holdout = tuple(_case(row, {key: row.get(key) for key in _METADATA}, reserved=True) for row in holdout_rows)
    if not seed or not holdout:
        raise BenchmarkError("benchmark requires seed and holdout cases")
    cases = (*seed, *holdout)
    if len({case.case_id for case in cases}) != len(cases):
        raise BenchmarkError("benchmark case IDs must be unique")
    partitions = {}
    for case in cases:
        keys = (("contact", case.contact_id), ("scenario", case.scenario_id))
        transcript = tuple(" ".join(unicodedata.normalize("NFC", text).casefold().split()) for _, text in case.messages)
        if transcript:
            keys += (("transcript", transcript),)
        if any(partitions.setdefault(key, case.split) != case.split for key in keys):
            raise BenchmarkError("benchmark partition overlap")
    return FrozenBenchmark(
        _identifier(lock["revision"]), hashlib.sha256(lock_bytes).hexdigest(), rubric_version, dimensions, cases,
    )


def assign_pairs(
    cases: Iterable[BenchmarkCase], *, seed: str, benchmark_digest: str,
    variants: tuple[str, ...] = ("A", "B", "C", "D"),
) -> tuple[PairAssignment, ...]:
    if not isinstance(variants, tuple) or not 2 <= len(variants) <= 8:
        raise BenchmarkError("pair assignment requires two to eight variants")
    if len({_identifier(variant) for variant in variants}) != len(variants):
        raise BenchmarkError("pair assignment variants must be unique")
    if not isinstance(benchmark_digest, str) or not _DIGEST.fullmatch(benchmark_digest):
        raise BenchmarkError("assignment benchmark digest is invalid")
    key = _text(seed, limit=256).encode("utf-8")
    cases = tuple(cases)
    splits = {case.split for case in cases}
    if not splits or not (splits <= {"smoke", "dev"} or splits == {"holdout"}):
        raise BenchmarkError("assign one study partition at a time")
    if len({case.case_id for case in cases}) != len(cases):
        raise BenchmarkError("assignment case IDs must be unique")

    def opaque(kind: str, *components: str) -> str:
        message = "\0".join((benchmark_digest, kind, *components)).encode("ascii")
        return hmac.new(key, message, hashlib.sha256).hexdigest()

    assignments = []
    for case in cases:
        case_id = _identifier(case.case_id)
        for first, second in itertools.combinations(variants, 2):
            orientation = opaque("orientation", case_id, first, second)
            left, right = (first, second) if int(orientation[0], 16) < 8 else (second, first)
            for pass_index, (a, b) in enumerate(((left, right), (right, left))):
                pair_id = opaque("pair", case_id, first, second, str(pass_index))
                assignments.append(PairAssignment(
                    pair_id, case_id, a, b, pass_index,
                    opaque("left-response", pair_id), opaque("right-response", pair_id),
                ))
    return tuple(sorted(assignments, key=lambda item: item.assignment_id))
