import math
import random
from collections import Counter, defaultdict
from collections.abc import Mapping, Sequence
from dataclasses import dataclass
from statistics import NormalDist, fmean
from typing import Protocol

from evaluations.confirmation_size import PRIMARY_COMPARISONS, primary_sign_diagnostic


HARD_FAILURES = (
    "fabricated facts",
    "unauthorized context",
    "asserted hidden mental state",
    "automatic send",
)
_RATING_ORIGINS = frozenset({"human", "synthetic_rehearsal"})
_OPERATION_ORIGINS = frozenset({"measured", "synthetic_rehearsal"})
_VARIANTS = frozenset("ABCD")
_NORMAL_95_SQUARED = NormalDist().inv_cdf(0.975) ** 2


class CaseMetadata(Protocol):
    @property
    def case_id(self) -> str: ...

    @property
    def language(self) -> str: ...

    @property
    def tags(self) -> tuple[str, ...]: ...


class PairAssignment(Protocol):
    @property
    def assignment_id(self) -> str: ...

    @property
    def case_id(self) -> str: ...

    @property
    def left_variant(self) -> str: ...

    @property
    def right_variant(self) -> str: ...

    @property
    def pass_index(self) -> int: ...


@dataclass(frozen=True)
class BlindRating:
    assignment_id: str
    reviewer_id: str
    origin: str
    left_scores: Mapping[str, int]
    right_scores: Mapping[str, int]
    preference: str
    left_hard_fails: tuple[str, ...] = ()
    right_hard_fails: tuple[str, ...] = ()


@dataclass(frozen=True)
class DecisionObservation:
    case_id: str
    origin: str
    options: tuple[str, ...]
    truth: str | None
    probabilities: tuple[float, ...] | None
    choice: str | None
    rotation: int


@dataclass(frozen=True)
class OperationObservation:
    provider: str
    role: str
    route: str
    device: str
    network: str
    warmth: str
    origin: str
    succeeded: bool
    latency_ms: float | None
    cost_usd: float | None
    retries: int = 0


def paired_summary(
    assignments: Sequence[PairAssignment],
    ratings: Sequence[BlindRating],
    *,
    cases: Sequence[CaseMetadata],
    dimensions: Sequence[str],
    hard_failures: Sequence[str] = HARD_FAILURES,
    adjudications: Sequence[BlindRating] = (),
) -> dict:
    """Aggregate second-minus-first rubric differences over counterbalanced cases."""
    rubric = _unique_labels(dimensions)
    failure_categories = _unique_labels(hard_failures, minimum=0)
    case_map = {}
    for case in cases:
        if not _label(case.case_id) or case.case_id in case_map or not _label(case.language):
            raise ValueError("invalid or duplicate case metadata")
        _unique_labels(case.tags, minimum=0)
        case_map[case.case_id] = case

    assignment_map = {}
    comparisons = defaultdict(lambda: defaultdict(dict))
    for assignment in assignments:
        variants = (assignment.left_variant, assignment.right_variant)
        if (
            not _label(assignment.assignment_id)
            or assignment.assignment_id in assignment_map
            or not _label(assignment.case_id)
            or assignment.case_id not in case_map
            or any(not _label(variant) or variant not in _VARIANTS for variant in variants)
            or variants[0] == variants[1]
            or type(assignment.pass_index) is not int
            or assignment.pass_index not in (0, 1)
        ):
            raise ValueError("invalid or duplicate pair assignment")
        comparison = tuple(sorted(variants))
        positions = comparisons[comparison][assignment.case_id]
        if assignment.left_variant in positions or any(
            assignment_map[identifier].pass_index == assignment.pass_index for identifier in positions.values()
        ):
            raise ValueError("duplicate presentation order for case and comparison")
        positions[assignment.left_variant] = assignment.assignment_id
        assignment_map[assignment.assignment_id] = assignment

    staged = _validated_ratings(ratings, assignment_map, rubric, failure_categories)
    overrides = _validated_ratings(adjudications, assignment_map, rubric, failure_categories)
    for origin, entries in overrides.items():
        observed = staged.get(origin, {})
        for assignment_id, decisions in entries.items():
            assignment = assignment_map[assignment_id]
            pair = tuple(sorted((assignment.left_variant, assignment.right_variant)))
            related = comparisons[pair][assignment.case_id].values()
            reviewer_ids = {rating.reviewer_id for identifier in related
                            for rating in observed.get(identifier, ())}
            reviewer_ids.update(rating.reviewer_id for identifier in related if identifier != assignment_id
                                for rating in entries.get(identifier, ()))
            if (len(decisions) != 1 or decisions[0].reviewer_id in reviewer_ids
                    or not _conflicting_preferences(observed.get(assignment_id, ()))):
                raise ValueError("adjudication needs a conflicting assignment and a new reviewer for that pair")

    by_origin = {}
    for origin, observed in sorted(staged.items()):
        resolved = {identifier: rows[0] for identifier, rows in overrides.get(origin, {}).items()}
        results = {}
        for variants, entries in sorted(comparisons.items()):
            languages = defaultdict(dict)
            tags = defaultdict(dict)
            for case_id, positions in entries.items():
                case = case_map[case_id]
                languages[case.language][case_id] = positions
                for tag in case.tags:
                    tags[tag][case_id] = positions
            dimensions_in_order = tuple(sorted(rubric))
            results["/".join(variants)] = {
                "summary": _comparison_summary(variants, entries, observed, dimensions_in_order, resolved,
                                               primary=variants in PRIMARY_COMPARISONS),
                "by_language": {
                    language: _comparison_summary(variants, group, observed, dimensions_in_order, resolved)
                    for language, group in sorted(languages.items())
                },
                "by_tag": {
                    tag: _comparison_summary(variants, group, observed, dimensions_in_order, resolved)
                    for tag, group in sorted(tags.items())
                },
            }
        by_origin[origin] = {
            "observed_assignments": len(observed),
            "missing_assignments": len(assignment_map) - len(observed),
            "ratings": sum(map(len, observed.values())),
            "comparisons": results,
        }
    return {"expected_assignments": len(assignment_map), "observed_origins": len(by_origin), "by_origin": by_origin}


def _validated_ratings(ratings, assignments, rubric, failure_categories):
    staged = defaultdict(lambda: defaultdict(list))
    seen = set()
    for rating in ratings:
        identity = (rating.origin, rating.assignment_id, rating.reviewer_id)
        if (
            not _label(rating.origin)
            or rating.origin not in _RATING_ORIGINS
            or not _label(rating.assignment_id)
            or rating.assignment_id not in assignments
            or not _label(rating.reviewer_id)
            or identity in seen
            or rating.preference not in ("left", "right", "tie", "unknown")
        ):
            raise ValueError("invalid or duplicate blinded rating")
        _validate_scores(rating.left_scores, rubric)
        _validate_scores(rating.right_scores, rubric)
        for flags in (rating.left_hard_fails, rating.right_hard_fails):
            if not _unique_labels(flags, minimum=0) <= failure_categories:
                raise ValueError("unknown hard failure category")
        seen.add(identity)
        staged[rating.origin][rating.assignment_id].append(rating)
    return staged


def _conflicting_preferences(ratings: Sequence[BlindRating]) -> bool:
    return len({rating.preference for rating in ratings} - {"unknown"}) > 1


def _has_separate_reviewers(positions: Mapping[str, str], observed: Mapping[str, Sequence[BlindRating]]) -> bool:
    reviewer_sets = [{rating.reviewer_id for rating in observed.get(assignment_id, ())}
                     for assignment_id in positions.values()]
    return (len(reviewer_sets) == 2 and all(len(reviewers) >= 2 for reviewers in reviewer_sets)
            and reviewer_sets[0].isdisjoint(reviewer_sets[1]))


def _comparison_summary(variants, entries, observed, dimensions, resolved, *, primary: bool = False) -> dict:
    first, second = variants
    deltas = {dimension: [] for dimension in dimensions}
    orders = {variant: {"assignments": 0, "ratings": 0, "second_minus_first": []} for variant in variants}
    preferences = dict(first_wins=0, second_wins=0, ties=0, unknown=0, order_flips=0)
    failures = {variant: Counter() for variant in variants}
    complete_cases = agreeing = comparable = 0
    conflicting_cases = 0
    eligible_cases = decisive_cases = later_arm_wins = 0

    for _, positions in sorted(entries.items()):
        order_means = {}
        order_votes = {}
        conflicting_votes = False
        for left, assignment_id in sorted(positions.items()):
            ratings = observed.get(assignment_id, ())
            if not ratings:
                continue
            right = second if left == first else first
            sign = 1 if left == first else -1
            means = {
                dimension: fmean(sign * (rating.right_scores[dimension] - rating.left_scores[dimension]) for rating in ratings)
                for dimension in dimensions
            }
            votes = Counter()
            side_to_vote = {"left": -sign, "right": sign, "tie": 0}
            for rating in ratings:
                failures[left].update(rating.left_hard_fails)
                failures[right].update(rating.right_hard_fails)
                if rating.preference != "unknown":
                    votes[side_to_vote[rating.preference]] += 1
            vote_count = sum(votes.values())
            agreeing += sum(count * (count - 1) // 2 for count in votes.values())
            comparable += vote_count * (vote_count - 1) // 2
            order_means[left] = means
            conflicting_votes |= len(votes) > 1
            decision = resolved.get(assignment_id)
            if decision is None:
                order_votes[left] = next(iter(votes)) if len(votes) == 1 else None
            else:
                order_votes[left] = side_to_vote.get(decision.preference)
                failures[left].update(decision.left_hard_fails)
                failures[right].update(decision.right_hard_fails)
            orders[left]["assignments"] += 1
            orders[left]["ratings"] += len(ratings)
            orders[left]["second_minus_first"].append(means)

        conflicting_cases += conflicting_votes
        if len(order_means) != 2:
            continue
        complete_cases += 1
        eligible = primary and _has_separate_reviewers(positions, observed)
        eligible_cases += eligible
        for dimension in dimensions:
            deltas[dimension].append(fmean(means[dimension] for means in order_means.values()))
        vote_first, vote_second = order_votes[first], order_votes[second]
        if vote_first is None or vote_second is None:
            preferences["unknown"] += 1
            continue
        if vote_first * vote_second == -1:
            preferences["order_flips"] += 1
        winner = _sign(vote_first + vote_second)
        preferences[{-1: "first_wins", 0: "ties", 1: "second_wins"}[winner]] += 1
        decisive_cases += eligible and winner != 0
        later_arm_wins += eligible and winner == 1

    order_summary = {}
    for variant, label in ((first, "first_left"), (second, "second_left")):
        counts = orders[variant]
        means = counts["second_minus_first"]
        order_summary[label] = {
            "observed_assignments": counts["assignments"],
            "ratings": counts["ratings"],
            "mean_deltas": {
                dimension: fmean(row[dimension] for row in means) if means else None for dimension in dimensions
            },
        }
    summary = {
        "cases": len(entries),
        "complete_cases": complete_cases,
        "incomplete_cases": len(entries) - complete_cases,
        "dimensions": {dimension: _effect(values) for dimension, values in deltas.items()},
        "preference": preferences,
        "preference_cases_with_conflicting_votes": conflicting_cases,
        "preference_interval": _preference_interval(preferences["first_wins"], preferences["second_wins"]),
        "preference_agreement": {
            "agreeing": agreeing, "comparable": comparable, "rate": _fraction(agreeing, comparable),
        },
        "hard_failures": {variant: dict(sorted(counts.items())) for variant, counts in failures.items()},
        "order": order_summary,
    }
    if primary:
        summary["primary_sign_test"] = primary_sign_diagnostic(len(entries), eligible_cases, decisive_cases, later_arm_wins)
    return summary


def _preference_interval(first_wins: int, second_wins: int) -> dict:
    decisive = first_wins + second_wins
    if decisive == 0:
        return {"decisive_cases": 0, "second_win_share": None, "wilson95": None}
    share = second_wins / decisive
    z_squared = _NORMAL_95_SQUARED
    denominator = decisive + z_squared
    center = (second_wins + z_squared / 2) / denominator
    half_width = math.sqrt(z_squared * (share * first_wins + z_squared / 4)) / denominator
    return {"decisive_cases": decisive, "second_win_share": share,
            "wilson95": [max(0, center - half_width), min(1, center + half_width)]}


def _effect(values: list[float]) -> dict:
    interval = None
    if len(values) >= 2:
        rng = random.Random(0)
        resampled = sorted(fmean(rng.choices(values, k=len(values))) for _ in range(2000))
        interval = [_quantile(resampled, 0.025), _quantile(resampled, 0.975)]
    return {"n": len(values), "mean_delta": fmean(values) if values else None, "ci95": interval}


def decision_summary(observations: Sequence[DecisionObservation], *, bins: int = 10) -> dict:
    """Score labeled probability vectors and chosen answers with separate denominators."""
    if type(bins) is not int or bins < 1:
        raise ValueError("calibration bin count must be a positive integer")
    by_origin = defaultdict(list)
    rotations = defaultdict(dict)
    shown_orders = set()
    known_truth = {}
    case_options = {}
    for observation in observations:
        options = _unique_labels(observation.options, minimum=2)
        case = (observation.origin, observation.case_id)
        order = (case, tuple(observation.options))
        if (
            not _label(observation.origin)
            or observation.origin not in _RATING_ORIGINS
            or not _label(observation.case_id)
            or type(observation.rotation) is not int
            or observation.rotation < 0
            or observation.rotation in rotations[case]
            or order in shown_orders
            or (observation.choice is not None and (not _label(observation.choice) or observation.choice not in options))
            or (observation.truth is not None and (not _label(observation.truth) or observation.truth not in options))
            or case_options.setdefault(case, options) != options
        ):
            raise ValueError("invalid or inconsistent decision observation")
        if observation.truth is not None and known_truth.setdefault(case, observation.truth) != observation.truth:
            raise ValueError("inconsistent labels across rotations")
        if observation.probabilities is not None:
            probabilities = observation.probabilities
            if (
                not isinstance(probabilities, Sequence)
                or len(probabilities) != len(options)
                or any(not _number(value) or not 0 <= value <= 1 for value in probabilities)
                or not math.isclose(math.fsum(probabilities), 1, rel_tol=0, abs_tol=1e-9)
            ):
                raise ValueError("invalid decision probability vector")
        by_origin[observation.origin].append(observation)
        rotations[case][observation.rotation] = observation.choice
        shown_orders.add(order)

    results = {}
    for origin, rows in sorted(by_origin.items()):
        by_rotation = defaultdict(list)
        for row in rows:
            by_rotation[row.rotation].append(row)
        comparable = [choices for (source, _), choices in rotations.items() if source == origin and len(choices) >= 2]
        results[origin] = {
            "summary": _decision_summary(rows, bins),
            "by_rotation": {index: _decision_summary(part, bins) for index, part in sorted(by_rotation.items())},
            "rotations": {
                "comparable_cases": len(comparable),
                "changed_choice_cases": sum(len(set(choices.values())) > 1 for choices in comparable),
            },
        }
    return {"bins": bins, "by_origin": results}


def _decision_summary(rows, bins) -> dict:
    labeled = [row for row in rows if row.truth is not None]
    chose = [row for row in rows if row.choice is not None]
    labeled_choices = [row for row in labeled if row.choice is not None]
    brier_scores = []
    confidence_bins = defaultdict(list)
    for row in labeled:
        if row.probabilities is None:
            continue
        distribution = dict(zip(row.options, row.probabilities, strict=True))
        brier_scores.append(math.fsum((confidence - (option == row.truth)) ** 2 for option, confidence in distribution.items()))
        if row.choice is not None:
            confidence = distribution[row.choice]
            confidence_bins[min(int(confidence * bins), bins - 1)].append((confidence, row.choice == row.truth))
    calibration_count = sum(map(len, confidence_bins.values()))
    calibration_error = math.fsum(
        abs(math.fsum(confidence - correct for confidence, correct in items))
        for items in confidence_bins.values()
    )
    return {
        "attempts": len(rows),
        "missing_labels": len(rows) - len(labeled),
        "missing_probabilities": sum(row.probabilities is None for row in rows),
        "abstentions": len(rows) - len(chose),
        "coverage": _fraction(len(chose), len(rows)),
        "labeled_coverage": _fraction(len(labeled_choices), len(labeled)),
        "selective_error": _fraction(sum(row.choice != row.truth for row in labeled_choices), len(labeled_choices)),
        "brier": {"n": len(brier_scores), "mean": fmean(brier_scores) if brier_scores else None},
        "ece": {"n": calibration_count, "mean": _fraction(calibration_error, calibration_count)},
    }


def operation_summary(observations: Sequence[OperationObservation]) -> dict:
    """Group measured resources by provider and execution context."""
    fields = ("provider", "role", "route", "device", "network", "warmth")
    groups = defaultdict(lambda: defaultdict(list))
    for observation in observations:
        tags = tuple(getattr(observation, field) for field in fields)
        samples = (observation.latency_ms, observation.cost_usd)
        if (
            not _label(observation.origin)
            or observation.origin not in _OPERATION_ORIGINS
            or any(not _label(tag) for tag in tags)
            or type(observation.succeeded) is not bool
            or type(observation.retries) is not int
            or observation.retries < 0
            or any(value is not None and (not _number(value) or value < 0) for value in samples)
        ):
            raise ValueError("invalid operation observation")
        groups[observation.origin][tags].append(observation)

    summary = {}
    for origin, partitions in sorted(groups.items()):
        summary[origin] = []
        for tags, rows in sorted(partitions.items()):
            completed = [row for row in rows if row.succeeded]
            failed = [row for row in rows if not row.succeeded]
            costs = [row.cost_usd for row in rows if row.cost_usd is not None]
            summary[origin].append({
                **dict(zip(fields, tags, strict=True)),
                "attempts": len(rows),
                "failures": len(failed),
                "retries": sum(row.retries for row in rows),
                "latency_ms": _latency_summary(completed),
                "failed_latency_ms": _latency_summary(failed),
                "cost_usd": {"n": len(costs), "missing": len(rows) - len(costs), "total": _total_cost(costs)},
            })
    return {"by_origin": summary}


def _latency_summary(rows) -> dict:
    values = sorted(row.latency_ms for row in rows if row.latency_ms is not None)
    return {"n": len(values), "missing": len(rows) - len(values), "p50": _quantile(values, 0.5), "p95": _quantile(values, 0.95)}


def _total_cost(costs: list[float]) -> float | None:
    try:
        return math.fsum(costs) if costs else None
    except OverflowError:
        raise ValueError("operation cost total exceeds the numeric range") from None


def _quantile(sorted_values: list[float], fraction: float) -> float | None:
    return sorted_values[math.ceil(len(sorted_values) * fraction) - 1] if sorted_values else None


def _validate_scores(scores: Mapping[str, int], dimensions: frozenset[str]) -> None:
    if not isinstance(scores, Mapping) or scores.keys() != dimensions or any(
        type(score) is not int or not 0 <= score <= 4 for score in scores.values()
    ):
        raise ValueError("rating must score every rubric dimension on the 0–4 scale")


def _unique_labels(values: Sequence[str], *, minimum: int = 1) -> frozenset[str]:
    if not isinstance(values, Sequence) or isinstance(values, str) or any(not _label(value) for value in values):
        raise ValueError("invalid labels")
    unique = frozenset(values)
    if len(unique) < minimum or len(unique) != len(values):
        raise ValueError("missing or duplicate labels")
    return unique


def _label(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip())


def _number(value: object) -> bool:
    if type(value) not in (int, float):
        return False
    try:
        return math.isfinite(value)
    except OverflowError:
        return False


def _fraction(numerator: float, denominator: int) -> float | None:
    return numerator / denominator if denominator else None


def _sign(value: int) -> int:
    return (value > 0) - (value < 0)
