import argparse
import json
from dataclasses import dataclass
from decimal import Decimal, InvalidOperation, localcontext
from fractions import Fraction
from math import ceil, comb


PRIMARY_COMPARISONS = (("A", "B"), ("B", "C"), ("C", "D"))
_MAX_CASES = 10_000


@dataclass(frozen=True)
class Sensitivity:
    decisive_cases: int
    critical_wins: int | None
    null_tail: Fraction | None
    power: Decimal

    @property
    def all_primary_power_lower_bound(self) -> Decimal:
        return max(Decimal(0), 1 - len(PRIMARY_COMPARISONS) * (1 - self.power))


def primary_sign_diagnostic(cases: int, eligible_cases: int, decisive_cases: int, later_arm_wins: int) -> dict:
    if decisive_cases:
        equally_likely = 1 << decisive_cases
        if later_arm_wins * 2 <= decisive_cases:
            tail_count = equally_likely - sum(comb(decisive_cases, wins) for wins in range(later_arm_wins))
        else:
            tail_count = sum(comb(decisive_cases, losses) for losses in range(decisive_cases - later_arm_wins + 1))
        with localcontext() as context:
            context.prec = 50
            one_sided_p = str(Decimal(tail_count) / equally_likely)
            bonferroni_p = str(Decimal(min(equally_likely, len(PRIMARY_COMPARISONS) * tail_count)) / equally_likely)
    else:
        one_sided_p = bonferroni_p = None
    return {
        "cases": cases, "eligible_cases": eligible_cases,
        "decisive_cases": decisive_cases, "later_arm_wins": later_arm_wins,
        "one_sided_p": one_sided_p, "bonferroni_p": bonferroni_p,
    }


def _sensitivity(cases: int, alpha: Fraction, win_rate: Decimal) -> Sensitivity:
    outcomes = 1 << cases
    max_tail_count = outcomes * alpha.numerator // alpha.denominator
    if max_tail_count == 0:
        return Sensitivity(cases, None, None, Decimal(0))

    tail_count, combinations = 0, 1
    for wins in range(cases, -1, -1):
        if tail_count + combinations > max_tail_count:
            minimum_wins = wins + 1
            break
        tail_count += combinations
        combinations = combinations * wins // (cases - wins + 1)

    with localcontext() as context:
        context.prec = 50
        term = win_rate ** cases
        power = term
        for wins in range(cases, minimum_wins, -1):
            term *= wins * (1 - win_rate) / ((cases - wins + 1) * win_rate)
            power += term
    return Sensitivity(cases, minimum_wins, Fraction(tail_count, outcomes), min(Decimal(1), power))


def _probability(value: str) -> Decimal:
    try:
        probability = Decimal(value)
    except InvalidOperation:
        raise argparse.ArgumentTypeError("enter a finite decimal probability") from None
    if (not probability.is_finite() or not 0 <= probability <= 1
            or probability.as_tuple().exponent < -24):
        raise argparse.ArgumentTypeError("enter a probability from 0 to 1 with at most 24 decimal places")
    return probability


def _case_count(value: str) -> int:
    count = int(value)
    if not 1 <= count <= _MAX_CASES:
        raise argparse.ArgumentTypeError(f"enter a case count from 1 to {_MAX_CASES}")
    return count


def _power_for_scope(row: Sensitivity, scope: str) -> Decimal:
    return row.power if scope == "each" else row.all_primary_power_lower_bound


def _retention_window(enrolled: int, retained: Fraction, alpha: Fraction, args: argparse.Namespace) -> dict | None:
    if enrolled > _MAX_CASES:
        return None
    minimum = ceil(enrolled * retained)
    rows = (_sensitivity(count, alpha, args.decisive_win_rate) for count in range(minimum, enrolled + 1))
    weakest = min(rows, key=lambda row: _power_for_scope(row, args.power_scope))
    power = _power_for_scope(weakest, args.power_scope)
    return {
        "minimum_decisive_cases": minimum, "maximum_decisive_cases": enrolled,
        "weakest_power_decisive_cases": weakest.decisive_cases, "weakest_power": float(power),
        "target_holds": power >= args.target_power,
    }


def _plan(args: argparse.Namespace, alpha: Fraction) -> tuple[Sensitivity, dict]:
    found = False
    for count in range(1, args.max_decisive_cases + 1):
        row = _sensitivity(count, alpha, args.decisive_win_rate)
        if _power_for_scope(row, args.power_scope) >= args.target_power:
            found = True
            break
    retained = 1 - Fraction(args.nondecisive_rate)
    enrolled = ceil(row.decisive_cases / retained) if found else None
    planning = {
        "target_met": found, "power_scope": args.power_scope, "target_power": str(args.target_power),
        "nondecisive_rate": str(args.nondecisive_rate), "max_decisive_cases": args.max_decisive_cases,
        "planned_case_count": enrolled,
        "retention_window": None if enrolled is None else _retention_window(enrolled, retained, alpha, args),
    }
    if args.check_enrolled_cases is not None:
        planning["checked_retention_window"] = _retention_window(args.check_enrolled_cases, retained, alpha, args)
    return row, planning


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Plan U12 paired preference sample sensitivity before collection.")
    commands = parser.add_subparsers(dest="command", required=True)
    evaluate = commands.add_parser("evaluate", help="Evaluate one decisive-case count.")
    plan = commands.add_parser("plan", help="Find the first decisive-case count meeting the target.")
    for command in (evaluate, plan):
        command.add_argument("--decisive-win-rate", type=_probability, required=True)
        command.add_argument("--family-alpha", type=_probability, default=Decimal("0.05"))
    evaluate.add_argument("--decisive-cases", type=_case_count, required=True)
    plan.add_argument("--target-power", type=_probability, required=True)
    plan.add_argument("--power-scope", choices=("each", "all"), required=True)
    plan.add_argument("--nondecisive-rate", type=_probability, required=True)
    plan.add_argument("--max-decisive-cases", type=_case_count, default=1_000)
    plan.add_argument("--check-enrolled-cases", type=_case_count)
    args = parser.parse_args(argv)
    if not Decimal("0.5") < args.decisive_win_rate <= 1 or not 0 < args.family_alpha < 1:
        parser.error("require a decisive win rate above 0.5 and family alpha between 0 and 1")
    if args.command == "plan" and (not 0 < args.target_power < 1 or args.nondecisive_rate >= 1):
        parser.error("require target power between 0 and 1 and a nondecisive rate below 1")

    alpha = Fraction(args.family_alpha) / len(PRIMARY_COMPARISONS)
    if args.command == "plan":
        row, planning = _plan(args, alpha)
    else:
        row, planning = _sensitivity(args.decisive_cases, alpha, args.decisive_win_rate), {}
    print(json.dumps({
        "method": "one_sided_exact_sign_test_bonferroni",
        "primary_contrasts": [f"{later}>{first}" for first, later in PRIMARY_COMPARISONS],
        "family_alpha": str(args.family_alpha), "per_contrast_alpha": str(alpha),
        "decisive_win_rate": str(args.decisive_win_rate), "decisive_cases": row.decisive_cases,
        "critical_wins": row.critical_wins,
        "null_tail_at_critical": None if row.null_tail is None else float(row.null_tail),
        "per_contrast_power": float(row.power), "all_primary_power_lower_bound": float(row.all_primary_power_lower_bound),
        "release_evidence": False, **planning,
    }, indent=2, sort_keys=True, allow_nan=False))
    checked = planning.get("checked_retention_window")
    return int(not planning.get("target_met", True) or checked is not None and not checked["target_holds"])


if __name__ == "__main__":
    raise SystemExit(main())
