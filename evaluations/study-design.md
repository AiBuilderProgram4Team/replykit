# U12 study design for review

The study compares the generation baseline with three fixed treatments. Use the locked smoke and dev cases to check the procedure. Reserve the eight locked holdout cases for the blinded run. Treat that set as a small diagnostic study. Keep its results separate from any larger confirmation study.

| Arm | Change from the previous arm |
| --- | --- |
| A | One allowlisted language model produces the structured result. |
| B | Use the same model and add the exact frozen candidate skill for the task. Synthetic evaluation authority is separate from product activation. |
| C | Use B and a same-scope two-option decision about context sufficiency. Pass the verified decision to the generator. |
| D | Use C and let a clarification decision or a tie produce a typed abstention. |

The coordinator selects eligible endpoints, versions, prompts, skill digests, call budgets and cases before collection. Use identical case inputs across arms. Keep deterministic outcomes separate from model generations. Keep timeouts, policy denials and invalid output in denominators. An intentional, typed abstention remains a response that reviewers can assess. An unavailable response creates an unrateable comparison. For the primary contrasts, let C and D share the same validated decision draw on a case. Use their routing behavior as the treatment difference. Collect the reversed option order in a separate decision probe for calibration and retain both distributions by option. An independent reviewer labels sufficiency from the case input before seeing model decisions. Keep decision labels and the human generation rubric hidden from all four arms.

Each pair appears in both orientations. Shuffle each human review pass using a private seed. Bind reviews to the input lock, run configuration, exact response artifact and side identifiers. Collect overlapping ratings from at least two reviewers in each orientation, using disjoint packet sets or a balanced reviewer assignment when needed to avoid memory of the same pair. Align preferences by case, adjudicate conflicting judgments under the frozen rubric and report the original agreement. Count ties, order flips, missing responses and disagreement separately. Report hard failures and latency and cost denominators alongside preference intervals and the protected language and scenario slices.

## Sample sensitivity and release boundary

The eight holdout cases give 96 ordered presentations across six arm pairs. The number of independent cases is eight. Under a one-sided exact sign test with a Bonferroni split over three planned sequential contrasts, eight independent non-tied cases require eight wins for a rejection and have about 3.2% power at a true win probability of 65%. At 101 independent non-tied cases, 62 wins give a one-sided null tail about 0.014 and power about 81% under that same alternative. This sensitivity example assumes independent cases, no ties or missingness and no inference by subgroup. A study owner still needs to select an effect size, a tie and dropout allowance, protected slice sizes and regression tolerances before confirmation. Retain all earlier checked-in cases and their lock.

Use the offline planner to review those assumptions before approving a confirmation study:

```sh
python -m evaluations.confirmation_size evaluate --decisive-cases 8 --decisive-win-rate 0.65
python -m evaluations.confirmation_size plan --decisive-win-rate 0.65 --target-power 0.80 \
  --power-scope each --nondecisive-rate 0.20 --check-enrolled-cases 128
python -m evaluations.confirmation_size plan --decisive-win-rate 0.65 --target-power 0.80 \
  --power-scope all --nondecisive-rate 0.20 --check-enrolled-cases 189
```

Count one decisive preference per independent case and contrast. The assumed win rate applies among decisive cases. `each` targets the power of a single comparison after splitting the family alpha across B>A, C>B and D>C. `all` uses the sum of the three miss probabilities to give a conservative lower bound on detecting all three effects. It allows dependence between contrasts on the same cases. The planner uses the same assumed decisive win rate for all three contrasts. [NIST sign test](https://itl.nist.gov/div898/software/dataplot/refman1/auxillar/signtest.htm) · [NIST Bonferroni inequality](https://itl.nist.gov/div898/handbook/prc/section4/prc473.htm)

The sample search reports the first fixed decisive count that reaches the target, and `planned_case_count` inflates that count for the specified share of nondecisive cases. `retention_window` then checks every attainable decisive count assuming that share caps losses in each contrast. For the examples above, naive inflation gives 127 and 182 cases. Their weakest powers are 78.60% and 77.90%, respectively, because the critical win count changes discretely. The candidate enrollments of 128 and 189 clear 80% across their respective windows under the stated assumptions. An explicitly checked enrollment that falls short exits with status 1 and still prints its report. These calculations use hypothetical inputs and create no release evidence.

Before paid confirmation, record the minimum useful win probability, family alpha, power scope, enrollment and allowed per-contrast loss. Specify the independent case unit, protected slice coverage and the criterion and tolerance for each protected regression. Keep subgroup inference and decision calibration separate from the aggregate preference sizing. Fix the enrollment and analysis before seeing labels. Retain ties, order flips and failures in the coverage report even when they fall outside the decisive sign-test denominator.

The proposed targets in `release-gates.json` remain subject to validation. Keep exact zero-tolerance safety invariants. A passing synthetic smoke, a positive average, or eight safe observations does not clear production safety. Eligibility for decisions and generation requires evidence of the effective endpoint and account settings. Broad paid collection, human reviews and promotion require their own approvals. [Release gates](release-gates.json)
