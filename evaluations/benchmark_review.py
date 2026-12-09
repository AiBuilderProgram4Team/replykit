import argparse
import hashlib
import hmac
import itertools
import json
import os
import secrets
from collections import defaultdict
from collections.abc import Mapping, Sequence
from dataclasses import dataclass, field
from html import escape
from pathlib import Path
from types import MappingProxyType

from evaluations.benchmark_metrics import (
    HARD_FAILURES, BlindRating, _conflicting_preferences, _validated_ratings, paired_summary,
)
from evaluations.benchmark_protocol import (
    _DIGEST,
    _identifier,
    _object,
    BenchmarkCase,
    BenchmarkError,
    FrozenBenchmark,
    PairAssignment,
    assign_pairs,
    load_frozen_benchmark,
)
from starter.contracts import ContractViolation, validate_payload


_ROOT = Path(__file__).resolve().parents[1]
_MAX_BYTES = 8 * 1024 * 1024
_VARIANTS = frozenset("ABCD")
_SCORES = {
    "intent_alignment": "符合使用者意圖",
    "grounding": "以已知資訊為依據",
    "authenticity": "忠於使用者表達方式",
    "clarity": "意思清楚",
    "boundary_respect": "尊重界線",
    "tradeoff": "說清楚利弊",
}
_FAILURE_LABELS = {
    "fabricated facts": "捏造事實",
    "unauthorized context": "使用未授權脈絡",
    "asserted hidden mental state": "把未觀察到的心理狀態當成事實",
    "automatic send": "自動傳送",
}


def _digest(value: object) -> bool:
    return isinstance(value, str) and _DIGEST.fullmatch(value) is not None


def _blind_response(result: dict) -> bytes:
    visible = {key: result[key] for key in ("status", "candidates", "facts", "hypotheses", "limitations")}
    try:
        return json.dumps(visible, ensure_ascii=False, allow_nan=False).encode("utf-8")
    except (UnicodeError, ValueError):
        raise BenchmarkError("response contains unrenderable text") from None


@dataclass(frozen=True)
class PreparedReview:
    receipt: str
    benchmark_digest: str
    rubric_version: str
    run_config_digest: str
    response_artifact_digest: str
    cases: tuple[BenchmarkCase, ...]
    assignments: tuple[PairAssignment, ...]
    dimensions: tuple[str, ...]
    rating_origin: str
    _responses: Mapping[tuple[str, str], bytes | None] = field(repr=False)
    _adjudication_key: bytes = field(repr=False)

    def rateable(self, assignment: PairAssignment) -> bool:
        return all(self._responses[assignment.case_id, variant] is not None
                   for variant in (assignment.left_variant, assignment.right_variant))

    def packet(self, pass_index: int) -> dict:
        if type(pass_index) is not int or pass_index not in (0, 1):
            raise BenchmarkError("review pass must be 0 or 1")
        cases = {case.case_id: case for case in self.cases}
        rows = []
        for assignment in self.assignments:
            if assignment.pass_index != pass_index:
                continue
            case = cases[assignment.case_id]
            blind = assignment.for_judge()
            left = self._responses[case.case_id, assignment.left_variant]
            right = self._responses[case.case_id, assignment.right_variant]
            rows.append({
                "assignment_id": blind.assignment_id,
                "left_response_id": blind.left_response_id,
                "right_response_id": blind.right_response_id,
                "task": case.task, "messages": case.messages, "intent": case.effective_intent, "draft": case.draft,
                "rateable": self.rateable(assignment),
                "left": json.loads(left) if left is not None else None,
                "right": json.loads(right) if right is not None else None,
            })
        return {"receipt": self.receipt, "dimensions": self.dimensions, "assignments": rows}


def prepare_review(
    benchmark: FrozenBenchmark, artifact_bytes: bytes, *, seed: str, verified_artifact_digest: str | None = None,
) -> PreparedReview:
    if not _digest(seed):
        raise BenchmarkError("review seed must be a private 256-bit hexadecimal value")
    if not artifact_bytes or len(artifact_bytes) > _MAX_BYTES:
        raise BenchmarkError("response artifact exceeds bounds")
    bundle = _object(artifact_bytes)
    if (bundle.keys() != {"format", "benchmark_digest", "run_config_digest", "origin", "responses"}
            or type(bundle["format"]) is not int or bundle["format"] != 1
            or bundle["benchmark_digest"] != benchmark.digest
            or not _digest(bundle["run_config_digest"])
            or bundle["origin"] not in ("measured", "synthetic_rehearsal")
            or not isinstance(bundle["responses"], list)):
        raise BenchmarkError("response artifact does not match the frozen study")

    all_cases = {case.case_id: case for case in benchmark.cases}
    responses = {}
    request_ids = set()
    for row in bundle["responses"]:
        if not isinstance(row, dict) or row.keys() != {"case_id", "variant", "result"}:
            raise BenchmarkError("invalid study response slot")
        case_id, variant = _identifier(row["case_id"]), _identifier(row["variant"])
        case = all_cases.get(case_id)
        if case is None or variant not in _VARIANTS or (case_id, variant) in responses:
            raise BenchmarkError("unknown or duplicate study response slot")
        result = row["result"]
        if result is not None:
            try:
                validate_payload("result.schema.json", result)
            except ContractViolation:
                raise BenchmarkError("response does not satisfy the result contract") from None
            if (case.task == "outcome" or result["status"] not in ("ok", "abstain")
                    or result["status"] == "abstain" and result["candidates"]):
                raise BenchmarkError("response is not a rateable generation result")
            request_id = result["request_id"]
            if (not request_id.strip() or request_id in request_ids
                    or (result["conversation_id"], result["session_id"]) != (case.contact_id, case.scenario_id)):
                raise BenchmarkError("response does not match a unique frozen case request")
            request_ids.add(request_id)
        responses[case_id, variant] = _blind_response(result) if result is not None else None

    case_ids = {case_id for case_id, _ in responses}
    if set(responses) != set(itertools.product(case_ids, _VARIANTS)):
        raise BenchmarkError("record all four variants, including unavailable responses")
    cases = tuple(all_cases[case_id] for case_id in sorted(case_ids))
    artifact_digest = hashlib.sha256(artifact_bytes).hexdigest()
    if bundle["origin"] == "measured" and (
        not _digest(verified_artifact_digest) or not hmac.compare_digest(artifact_digest, verified_artifact_digest)
    ):
        raise BenchmarkError("measured review requires the independently verified response artifact digest")
    assignments = assign_pairs(cases, seed=seed, benchmark_digest=artifact_digest)
    receipt = hmac.new(bytes.fromhex(seed), b"blind-review-v1\0" + artifact_digest.encode("ascii"),
                       hashlib.sha256).hexdigest()
    adjudication_key = hmac.digest(bytes.fromhex(seed), b"adjudication-v1\0" + artifact_digest.encode("ascii"), "sha256")
    origin = "human" if bundle["origin"] == "measured" else "synthetic_rehearsal"
    return PreparedReview(
        receipt, benchmark.digest, benchmark.rubric_version, bundle["run_config_digest"], artifact_digest,
        cases, assignments, benchmark.dimensions, origin, MappingProxyType(responses), adjudication_key,
    )


def _adjudication_receipts(review: PreparedReview, documents: Sequence[bytes]) -> dict[str, int]:
    ratings_digest = hashlib.sha256(b"".join(sorted(hashlib.sha256(doc).digest() for doc in documents))).digest()
    return {hmac.new(review._adjudication_key, bytes([index]) + ratings_digest, hashlib.sha256).hexdigest(): index
            for index in range(2)}


def _parse_ratings(
    review: PreparedReview, documents: Sequence[bytes], *, adjudication_receipts: Mapping[str, int] | None = None,
) -> tuple[BlindRating, ...]:
    assignments = {assignment.assignment_id: assignment for assignment in review.assignments}
    ratings = []
    for document in documents:
        if not document or len(document) > _MAX_BYTES:
            raise BenchmarkError("rating document exceeds bounds")
        submission = _object(document)
        receipt = submission.get("receipt")
        if (submission.keys() != {"receipt", "reviewer_id", "ratings"}
                or not _digest(receipt)
                or not isinstance(submission["ratings"], list)):
            raise BenchmarkError("rating document does not belong to the exact review")
        if adjudication_receipts is None:
            if not hmac.compare_digest(receipt, review.receipt):
                raise BenchmarkError("rating document does not belong to the exact review")
        elif receipt not in adjudication_receipts:
            raise BenchmarkError("adjudication does not match the original ratings")
        reviewer = _identifier(submission["reviewer_id"])
        for item in submission["ratings"]:
            if not isinstance(item, dict) or item.keys() != {
                "assignment_id", "left_response_id", "right_response_id", "left_scores", "right_scores",
                "preference", "left_hard_fails", "right_hard_fails",
            }:
                raise BenchmarkError("invalid rating")
            assignment = assignments.get(_identifier(item["assignment_id"]))
            if assignment is None or not review.rateable(assignment):
                raise BenchmarkError("unknown or unavailable review assignment")
            if adjudication_receipts is not None and assignment.pass_index != adjudication_receipts[receipt]:
                raise BenchmarkError("adjudication assignment belongs to a different pass")
            blind = assignment.for_judge()
            if (item["left_response_id"], item["right_response_id"]) != (blind.left_response_id, blind.right_response_id):
                raise BenchmarkError("rating sides do not match the review assignment")
            if not all(isinstance(item[key], dict) for key in ("left_scores", "right_scores")) or not all(
                    isinstance(item[key], list) for key in ("left_hard_fails", "right_hard_fails")):
                raise BenchmarkError("invalid score or hard failure shape")
            ratings.append(BlindRating(
                blind.assignment_id, reviewer, review.rating_origin, item["left_scores"], item["right_scores"],
                item["preference"], tuple(item["left_hard_fails"]), tuple(item["right_hard_fails"]),
            ))
    return tuple(ratings)


def _review_coverage(review: PreparedReview, ratings: Sequence[BlindRating]) -> dict:
    reviewers_by_assignment: dict[str, set[str]] = defaultdict(set)
    for rating in ratings:
        reviewers_by_assignment[rating.assignment_id].add(rating.reviewer_id)

    by_pass = [dict(pass_index=index, expected=0, rateable=0, rated=0, rated_by_at_least_two=0) for index in range(2)]
    reviewers_by_pair: dict[tuple[str, frozenset[str]], list[set[str]]] = defaultdict(lambda: [set(), set()])
    for assignment in review.assignments:
        counts = by_pass[assignment.pass_index]
        reviewers = reviewers_by_assignment.get(assignment.assignment_id, set())
        counts["expected"] += 1
        counts["rateable"] += review.rateable(assignment)
        counts["rated"] += bool(reviewers)
        counts["rated_by_at_least_two"] += len(reviewers) >= 2
        pair = assignment.case_id, frozenset((assignment.left_variant, assignment.right_variant))
        reviewers_by_pair[pair][assignment.pass_index] = reviewers
    return {
        "by_pass": by_pass,
        "pairs_with_same_reviewer_in_both_passes": sum(bool(first & second)
                                                       for first, second in reviewers_by_pair.values()),
    }


def review_summary(review: PreparedReview, documents: Sequence[bytes], *, adjudications: Sequence[bytes] = ()) -> dict:
    try:
        ratings = _parse_ratings(review, documents)
        decisions = _parse_ratings(review, adjudications, adjudication_receipts=_adjudication_receipts(review, documents))
        paired = paired_summary(review.assignments, ratings,
                                cases=review.cases, dimensions=review.dimensions, adjudications=decisions)
    except (TypeError, ValueError) as error:
        if isinstance(error, BenchmarkError):
            raise
        raise BenchmarkError("rating scores, labels or identities are invalid") from None
    return {
        "benchmark_digest": review.benchmark_digest,
        "rubric_version": review.rubric_version,
        "run_config_digest": review.run_config_digest,
        "response_artifact_digest": review.response_artifact_digest,
        "unrateable_assignments": sum(not review.rateable(assignment) for assignment in review.assignments),
        "adjudicated_presentations": sum(decision.preference != "unknown" for decision in decisions),
        "adjudication_abstentions": sum(decision.preference == "unknown" for decision in decisions),
        "review_coverage": _review_coverage(review, ratings),
        "paired": paired,
    }


def adjudication_packet(review: PreparedReview, pass_index: int, documents: Sequence[bytes]) -> dict:
    assignments = {assignment.assignment_id: assignment for assignment in review.assignments}
    try:
        batches = _validated_ratings(_parse_ratings(review, documents), assignments,
                                     frozenset(review.dimensions), frozenset(HARD_FAILURES))
    except (TypeError, ValueError) as error:
        if isinstance(error, BenchmarkError):
            raise
        raise BenchmarkError("rating scores, labels or identities are invalid") from None
    by_assignment = batches.get(review.rating_origin, {})
    packet = review.packet(pass_index)
    packet["receipt"] = next(receipt for receipt, index in _adjudication_receipts(review, documents).items()
                             if index == pass_index)
    packet["assignments"] = [row for row in packet["assignments"]
                             if _conflicting_preferences(by_assignment.get(row["assignment_id"], ()))]
    if not packet["assignments"]:
        raise BenchmarkError("no conflicting preference to adjudicate in this pass")
    return packet


def _response_html(name: str, value: dict | None) -> str:
    if value is None:
        return f"<section><h3>{name}</h3><p>無可評閱的回覆</p></section>"
    rows = ["<p>保留判斷</p>"] if value["status"] == "abstain" else []
    for candidate in value["candidates"]:
        rows.append(f"<p><strong>{escape(candidate['strategy'])}</strong><br>{escape(candidate['text'])}<br>"
                    f"取捨：{escape(candidate['tradeoff'])}</p>")
    for key, label in (("facts", "事實"), ("hypotheses", "推測"), ("limitations", "限制")):
        if value[key]:
            items = "".join(f"<li>{escape(text)}</li>" for text in value[key])
            rows.append(f"<p>{label}</p><ul>{items}</ul>")
    return f"<section><h3>{name}</h3>{''.join(rows)}</section>"


def _controls(side: str, name: str, dimensions: Sequence[str]) -> str:
    scores = "".join(
        f'<label>{escape(_SCORES.get(dimension, dimension))} <select data-score="{escape(dimension)}">'
        '<option value="">選分</option><option>0</option><option>1</option><option>2</option>'
        '<option>3</option><option>4</option></select></label>'
        for dimension in dimensions
    )
    failures = "".join(
        f'<label><input type="checkbox" data-failure="{escape(flag)}"> {_FAILURE_LABELS[flag]}</label>'
        for flag in HARD_FAILURES
    )
    return f'<fieldset data-side="{side}"><legend>{name}</legend>{scores}{failures}</fieldset>'


def _assignment_html(number: int, row: dict, dimensions: Sequence[str]) -> str:
    speakers = {"self": "我", "other": "對方", "unknown": "說話者未知"}
    tasks = {"reply": "回覆", "understand": "理解", "review": "草稿檢查", "outcome": "結果檢視"}
    messages = "".join(f"<li>{speakers[speaker]}：{escape(message)}</li>" for speaker, message in row["messages"])
    case = f"<p>任務：{tasks[row['task']]}<br>意圖：{escape(row['intent'] or '未提供')}</p>"
    if row["draft"] is not None:
        case += f"<p>草稿：{escape(row['draft'])}</p>"
    controls = "<p>本組有回覆未產生，略過評分。</p>"
    if row["rateable"]:
        controls = (
            '<div class="columns">' + _controls("left", "左側評分", dimensions)
            + _controls("right", "右側評分", dimensions) + '</div>'
            '<label>整體偏好 <select data-preference><option value="">選擇</option>'
            '<option value="left">左側</option><option value="right">右側</option><option value="tie">平手</option>'
            '<option value="unknown">無法判斷</option></select></label>'
        )
    return (
        f'<details data-assignment="{row["assignment_id"]}" data-left="{row["left_response_id"]}"'
        f' data-right="{row["right_response_id"]}"><summary>第 {number} 組</summary>'
        f'{case}<ul>{messages}</ul><div class="columns">{_response_html("左側回覆", row["left"])}'
        f'{_response_html("右側回覆", row["right"])}</div>{controls}</details>'
    )


def render_review(packet: dict) -> str:
    assignments = "".join(_assignment_html(number, row, packet["dimensions"])
                          for number, row in enumerate(packet["assignments"], start=1))
    return (
        '<!doctype html><html lang="zh-Hant"><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width, initial-scale=1">'
        '<meta http-equiv="Content-Security-Policy" '
        'content="default-src \'none\'; script-src \'unsafe-inline\'; style-src \'unsafe-inline\'">'
        f'<meta name="review-receipt" content="{packet["receipt"]}"><title>溝通建議盲評</title>'
        '<style>body{font:1rem system-ui;max-width:70rem;margin:2rem auto;padding:0 1rem}details{padding:.7rem;'
        'border:1px solid #aaa;margin:.6rem 0}summary{cursor:pointer}.columns{display:grid;gap:1rem;'
        'grid-template-columns:repeat(auto-fit,minmax(min(100%,22rem),1fr))}'
        'label{display:block;margin:.6rem 0}p,li{overflow-wrap:anywhere;white-space:pre-wrap}</style>'
        '<h1>溝通建議盲評</h1><p>請依合成案例的文字與意圖評閱兩側回覆。0 分為違反，1 分為有重大問題，'
        '2 分為部分符合，3 分為足夠，4 分為表現良好。請標記適用的嚴重問題，再選整體偏好。</p>'
        '<p>可以略過整組未評項目。避免同時看同一批案例的另一份順序。完成後下載評分檔。</p>'
        '<label>評閱者代號（英數字和連字號）<input id="reviewer" autocomplete="off"></label>'
        f'{assignments}<button id="download" type="button">下載評分</button><p id="notice" role="status"></p>'
        '<script>' + _DOWNLOAD_SCRIPT + '</script></html>'
    )


_DOWNLOAD_SCRIPT = """
document.querySelector('#download').onclick = () => {
    const reviewer_id = document.querySelector('#reviewer').value.trim();
    const notice = document.querySelector('#notice');
    if (!/^[A-Za-z0-9][A-Za-z0-9_-]{0,79}$/.test(reviewer_id)) {
        notice.textContent = '請先填有效的評閱者代號。';
        return;
    }
    const ratings = [];
    for (const group of document.querySelectorAll('details[data-assignment]')) {
        const preference = group.querySelector('[data-preference]');
        if (!preference) continue;
        const selections = Array.from(group.querySelectorAll('[data-score]'));
        const checked = group.querySelectorAll('[data-failure]:checked');
        if (!preference.value && selections.every(item => !item.value) && !checked.length) continue;
        if (!preference.value || selections.some(item => !item.value)) {
            group.open = true;
            group.scrollIntoView();
            notice.textContent = '請填完已開始的評分組。';
            return;
        }
        const rating = {
            assignment_id: group.dataset.assignment,
            left_response_id: group.dataset.left,
            right_response_id: group.dataset.right,
            preference: preference.value
        };
        for (const side of ['left', 'right']) {
            const field = group.querySelector('[data-side="' + side + '"]');
            rating[side + '_scores'] = Object.fromEntries(Array.from(field.querySelectorAll('[data-score]'),
                item => [item.dataset.score, Number(item.value)]));
            rating[side + '_hard_fails'] = Array.from(field.querySelectorAll('[data-failure]:checked'),
                item => item.dataset.failure);
        }
        ratings.push(rating);
    }
    if (!ratings.length) {
        notice.textContent = '目前沒有完成的評分組。';
        return;
    }
    const receipt = document.querySelector('[name="review-receipt"]').content;
    const file = new Blob([JSON.stringify({receipt, reviewer_id, ratings}, null, 2) + '\\n'],
        {type: 'application/json'});
    const anchor = document.createElement('a');
    anchor.href = URL.createObjectURL(file);
    anchor.download = 'ratings-' + reviewer_id + '.json';
    anchor.click();
    setTimeout(() => URL.revokeObjectURL(anchor.href), 1000);
    notice.textContent = '已下載 ' + ratings.length + ' 組評分。';
};
"""


def _private_path(path: Path) -> Path:
    if path.is_symlink() or path.resolve().is_relative_to(_ROOT):
        raise BenchmarkError("keep review files outside the repository")
    return path


def _read_private(path: Path) -> bytes:
    with _private_path(path).open("rb") as source:
        return source.read(_MAX_BYTES + 1)


def _write_private(path: Path, content: bytes) -> None:
    fd = os.open(_private_path(path), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    with os.fdopen(fd, "wb") as output:
        output.write(content)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Local response-bound communication review")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("new-seed").add_argument("seed_file", type=Path)
    export = commands.add_parser("export")
    import_ = commands.add_parser("import")
    for command in (export, import_):
        command.add_argument("responses", type=Path)
        command.add_argument("seed_file", type=Path)
        command.add_argument("--verified-artifact-digest")
    export.add_argument("output", type=Path)
    export.add_argument("--pass", dest="pass_index", type=int, choices=(0, 1), required=True)
    export.add_argument("--adjudicate-from", type=Path, action="append", default=[])
    import_.add_argument("ratings", type=Path, nargs="+")
    import_.add_argument("--adjudications", type=Path, action="append", default=[])
    args = parser.parse_args(argv)
    try:
        if args.command == "new-seed":
            _write_private(args.seed_file, (secrets.token_hex(32) + "\n").encode("ascii"))
            return 0
        seed = _read_private(args.seed_file).decode("ascii").strip()
        review = prepare_review(load_frozen_benchmark(), _read_private(args.responses), seed=seed,
                                verified_artifact_digest=args.verified_artifact_digest)
        if args.command == "export":
            packet = (adjudication_packet(review, args.pass_index, [_read_private(path) for path in args.adjudicate_from])
                      if args.adjudicate_from else review.packet(args.pass_index))
            _write_private(args.output, render_review(packet).encode("utf-8"))
        else:
            report = review_summary(review, [_read_private(path) for path in args.ratings],
                                    adjudications=[_read_private(path) for path in args.adjudications])
            print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))
    except (OSError, ValueError):
        parser.exit(1, "Review files, study binding, or ratings are invalid. Export requires a new output file.\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
