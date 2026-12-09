import argparse
import hashlib
import hmac
import json
import math
from collections import defaultdict
from collections.abc import Sequence
from dataclasses import dataclass, field, replace
from html import escape
from pathlib import Path

from evaluations.benchmark_metrics import DecisionObservation, decision_summary
from evaluations.benchmark_protocol import BenchmarkCase, BenchmarkError, FrozenBenchmark, _identifier, _object, load_frozen_benchmark
from evaluations.benchmark_review import _MAX_BYTES, _digest, _read_private, _write_private
from evaluations.benchmark_variants import _DECISION_OPTIONS
from services.runtime.harness import SUPPORTED_TASKS
from starter.contracts import ContractViolation, validate_payload


_SHOWN_ORDERS = (_DECISION_OPTIONS, _DECISION_OPTIONS[::-1])
_LABELS = (*_DECISION_OPTIONS, "unknown")


@dataclass(frozen=True)
class PreparedCalibration:
    receipt: str
    benchmark_digest: str
    run_config_digest: str
    decision_artifact_digest: str
    split: str
    _cases: tuple[tuple[str, BenchmarkCase], ...] = field(repr=False)
    _observations: tuple[DecisionObservation, ...] = field(repr=False)

    def packet(self) -> dict:
        return {
            "receipt": self.receipt,
            "cases": [{
                "case_ref": reference, "task": case.task, "intent": case.effective_intent,
                "messages": list(case.messages), "draft": case.draft,
            } for reference, case in self._cases],
        }


def _decision(result: object, options: tuple[str, ...]) -> tuple[tuple[float, ...] | None, str | None]:
    if result is None:
        return None, None
    try:
        validate_payload("decision-result.schema.json", result)
    except ContractViolation:
        raise BenchmarkError("observation violates the decision result contract") from None
    status, answer = result["status"], result["answer"]
    distribution = result["distribution"]
    if status == "abstain" and answer is None and not distribution:
        return None, None
    if status != "ok" or answer not in options or distribution.keys() != set(options):
        raise BenchmarkError("observation does not match the frozen decision options")
    total = math.fsum(distribution.values())
    if not math.isclose(total, 1.0, rel_tol=0, abs_tol=1e-6) or distribution[answer] != max(distribution.values()):
        raise BenchmarkError("observation has an invalid decision distribution")
    return tuple(distribution[option] / total for option in options), answer


def prepare_calibration(
    benchmark: FrozenBenchmark, artifact_bytes: bytes, *, seed: str, verified_artifact_digest: str | None = None,
) -> PreparedCalibration:
    if not _digest(seed):
        raise BenchmarkError("calibration requires a private 256-bit hexadecimal seed")
    if not artifact_bytes or len(artifact_bytes) > _MAX_BYTES:
        raise BenchmarkError("decision artifact exceeds bounds")
    artifact = _object(artifact_bytes)
    if (artifact.keys() != {"format", "benchmark_digest", "run_config_digest", "origin", "observations"}
            or type(artifact["format"]) is not int or artifact["format"] != 1
            or artifact["benchmark_digest"] != benchmark.digest or not _digest(artifact["run_config_digest"])
            or artifact["origin"] not in ("measured", "synthetic_rehearsal")
            or not isinstance(artifact["observations"], list) or not artifact["observations"]):
        raise BenchmarkError("decision artifact does not match the frozen benchmark")
    artifact_digest = hashlib.sha256(artifact_bytes).hexdigest()
    measured = artifact["origin"] == "measured"
    if measured and (not _digest(verified_artifact_digest)
                     or not hmac.compare_digest(verified_artifact_digest, artifact_digest)):
        raise BenchmarkError("measured calibration requires the independently verified decision artifact digest")

    cases = {case.case_id: case for case in benchmark.cases}
    selected, sources, observations = set(), set(), {}
    origin = "human" if measured else "synthetic_rehearsal"
    for row in artifact["observations"]:
        if not isinstance(row, dict) or row.keys() != {"case_id", "rotation", "options", "result"}:
            raise BenchmarkError("observation has an invalid shape")
        case_id, rotation = _identifier(row["case_id"]), row["rotation"]
        case = cases.get(case_id)
        if (case is None or case.task not in SUPPORTED_TASKS or not case.messages or not case.effective_intent
                or type(rotation) is not int or rotation not in (0, 1) or (case_id, rotation) in observations
                or row["options"] != list(_SHOWN_ORDERS[rotation])):
            raise BenchmarkError("observation does not match a unique frozen case and option order")
        result = row["result"]
        probabilities, choice = _decision(result, _SHOWN_ORDERS[rotation])
        if result is not None:
            sources.add((result["provider"], result["model_revision"]))
        selected.add(case_id)
        observations[case_id, rotation] = DecisionObservation(
            case_id, origin, _SHOWN_ORDERS[rotation], None, probabilities, choice, rotation,
        )
    splits = {cases[case_id].split for case_id in selected}
    if len(splits) != 1 or not measured and splits == {"holdout"}:
        raise BenchmarkError("calibration requires a single eligible frozen partition")
    if len(sources) > 1 or len(observations) != 2 * len(selected):
        raise BenchmarkError("record both rotated observations for each case using one provider revision")

    key = bytes.fromhex(seed)
    receipt = hmac.new(key, b"decision-calibration-v1\0" + artifact_digest.encode("ascii"), hashlib.sha256).hexdigest()

    def case_ref(case_id: str) -> str:
        return hmac.new(key, f"{receipt}\0{case_id}".encode("ascii"), hashlib.sha256).hexdigest()

    return PreparedCalibration(
        receipt, benchmark.digest, artifact["run_config_digest"], artifact_digest, next(iter(splits)),
        tuple(sorted((case_ref(case_id), cases[case_id]) for case_id in selected)),
        tuple(observations[key] for key in sorted(observations)),
    )


def calibration_report(prepared: PreparedCalibration, documents: Sequence[bytes]) -> dict:
    references = {reference: case.case_id for reference, case in prepared._cases}
    votes = defaultdict(set)
    seen = set()
    for document in documents:
        if not document or len(document) > _MAX_BYTES:
            raise BenchmarkError("label document exceeds bounds")
        data = _object(document)
        if (data.keys() != {"receipt", "reviewer_id", "labels"} or not _digest(data["receipt"])
                or not hmac.compare_digest(data["receipt"], prepared.receipt) or not isinstance(data["labels"], list)):
            raise BenchmarkError("label document does not belong to this calibration")
        reviewer = _identifier(data["reviewer_id"])
        for item in data["labels"]:
            if not isinstance(item, dict) or item.keys() != {"case_ref", "label"} or not _digest(item["case_ref"]):
                raise BenchmarkError("label has an invalid shape")
            case_id, label = references.get(item["case_ref"]), item["label"]
            if case_id is None or label not in _LABELS or (case_id, reviewer) in seen:
                raise BenchmarkError("label has an unknown case, invalid answer or duplicate reviewer")
            seen.add((case_id, reviewer))
            if label != "unknown":
                votes[case_id].add(label)
    consensus = {case_id: next(iter(labels)) for case_id, labels in votes.items() if len(labels) == 1}
    decision = decision_summary(tuple(replace(item, truth=consensus.get(item.case_id)) for item in prepared._observations))
    return {
        "benchmark_digest": prepared.benchmark_digest,
        "run_config_digest": prepared.run_config_digest,
        "decision_artifact_digest": prepared.decision_artifact_digest,
        "case_split": prepared.split,
        "recorded_labels": len(seen),
        "labeled_cases": len(consensus),
        "unlabeled_cases": len(references) - len(consensus),
        "conflicting_cases": sum(len(labels) > 1 for labels in votes.values()),
        "decision": decision,
    }


def _case_html(number: int, case: dict) -> str:
    speakers = {"self": "我", "other": "對方", "unknown": "說話者未知"}
    tasks = {"reply": "回覆", "understand": "理解", "review": "草稿檢查"}
    messages = "".join(f"<li>{speakers[speaker]}：{escape(text)}</li>" for speaker, text in case["messages"])
    draft = "" if case["draft"] is None else f"<p>草稿：{escape(case['draft'])}</p>"
    return (
        f'<fieldset><legend>第 {number} 組</legend><p>任務：{tasks[case["task"]]}<br>'
        f'意圖：{escape(case["intent"])}</p><ul>{messages}</ul>{draft}'
        f'<label>判斷 <select data-case="{escape(case["case_ref"])}">'
        '<option value="">暫未評閱</option><option value="respond">足以直接提供建議</option>'
        '<option value="clarify">應先請使用者釐清</option><option value="unknown">無法判斷</option>'
        '</select></label></fieldset>'
    )


def render_labels(packet: dict) -> str:
    cases = "".join(_case_html(number, case) for number, case in enumerate(packet["cases"], 1))
    return (
        '<!doctype html><html lang="zh-Hant"><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width, initial-scale=1">'
        '<meta http-equiv="Content-Security-Policy" '
        'content="default-src \'none\'; script-src \'unsafe-inline\'; style-src \'unsafe-inline\'">'
        f'<meta name="label-receipt" content="{escape(packet["receipt"])}"><title>溝通脈絡判斷</title>'
        '<style>body{font:1rem system-ui;max-width:44rem;margin:2rem auto;padding:0 1rem}'
        'fieldset{margin:.9rem 0}li,p{overflow-wrap:anywhere;white-space:pre-wrap}</style>'
        '<h1>溝通脈絡判斷</h1><p>請看選定的合成對話、任務與使用者意圖。請判斷這些資訊是否足以提供有根據的建議，'
        '還是應該先請使用者補充脈絡。可以選擇「無法判斷」，也可以略過未評閱的案例。</p>'
        '<label>評閱者代號（英數字和連字號）<input id="reviewer" autocomplete="off"></label>'
        f'{cases}<button id="download" type="button">下載判斷結果</button><p id="notice" role="status"></p>'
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
    const labels = Array.from(document.querySelectorAll('[data-case]'))
        .filter(control => control.value)
        .map(control => ({case_ref: control.dataset.case, label: control.value}));
    if (!labels.length) {
        notice.textContent = '目前沒有完成的判斷。';
        return;
    }
    const receipt = document.querySelector('[name="label-receipt"]').content;
    const file = new Blob([JSON.stringify({receipt, reviewer_id, labels}, null, 2) + '\\n'],
        {type: 'application/json'});
    const link = document.createElement('a');
    link.href = URL.createObjectURL(file);
    link.download = 'decision-labels-' + reviewer_id + '.json';
    link.click();
    setTimeout(() => URL.revokeObjectURL(link.href), 1000);
    notice.textContent = '已下載 ' + labels.length + ' 組判斷。';
};
"""


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Export and import response-bound decision calibration labels")
    commands = parser.add_subparsers(dest="command", required=True)
    export, import_ = commands.add_parser("export"), commands.add_parser("import")
    for command in (export, import_):
        command.add_argument("observations", type=Path)
        command.add_argument("seed_file", type=Path)
        command.add_argument("--verified-artifact-digest")
    export.add_argument("output", type=Path)
    import_.add_argument("labels", type=Path, nargs="+")
    args = parser.parse_args(argv)
    try:
        prepared = prepare_calibration(
            load_frozen_benchmark(), _read_private(args.observations), seed=_read_private(args.seed_file).decode("ascii").strip(),
            verified_artifact_digest=args.verified_artifact_digest,
        )
        if args.command == "export":
            _write_private(args.output, render_labels(prepared.packet()).encode("utf-8"))
        else:
            summary = calibration_report(prepared, [_read_private(path) for path in args.labels])
            print(json.dumps(summary, indent=2, sort_keys=True, allow_nan=False))
    except (OSError, ValueError):
        parser.exit(1, "Calibration files, artifact identity, or labels are invalid. Export requires a new output file.\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
