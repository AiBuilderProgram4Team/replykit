# Evaluation

The evaluation lock binds the synthetic smoke, development and held-out cases to the communication rubric. Holdout inputs stay reserved for the blinded comparison. The current holdout has no human labels.

Run the offline rehearsal from the repository root after activating the locked Python environment.

```sh
python -m evaluations.benchmark rehearse
python -m evaluations.benchmark check-ready
```

`rehearse` uses the smoke and development cases, deterministic fixture ratings and mock operation records. It checks the A/B/C/D pairing, aggregation, decision scoring and reporting with zero model calls. The output identifies the records as `synthetic_rehearsal`.

`check-ready` reports the frozen inputs and exits nonzero while benchmark evidence is missing. `openrouter_study_key_configured` checks the same local sources as the live study runner and reports presence and format only. A live comparison needs approved endpoints and verified account retention, pre-specified sample size and regression thresholds, authorized runs for all four variants, and human ratings of blinded outputs. Bind each rating to the frozen inputs, exact response artifacts and run configuration. Keep ratings and response artifacts outside the repository. Report aggregate results with the frozen rubric revision, paired uncertainty, subgroup and order effects, decision coverage and calibration, p50/p95, errors and cost. Release approval follows the [release gates](release-gates.json).

## Rehearse collection and human review

Run each partition separately. The collector exercises all four variants through the real request and decision validators with local fixture providers. It preserves explicit abstentions and records unavailable slots. Protected holdout cases are excluded from rehearsal.

```sh
review_dir=$(mktemp -d)
python -m evaluations.benchmark_collect "$review_dir/responses.json" --split smoke \
  --calibration-output "$review_dir/decisions.json" --operations-output "$review_dir/operations.json"
python -m evaluations.benchmark_review new-seed "$review_dir/seed.txt"
python -m evaluations.benchmark_review export "$review_dir/responses.json" "$review_dir/seed.txt" "$review_dir/pass-0.html" --pass 0
python -m evaluations.benchmark_review export "$review_dir/responses.json" "$review_dir/seed.txt" "$review_dir/pass-1.html" --pass 1
python -m evaluations.benchmark_calibration export "$review_dir/decisions.json" "$review_dir/seed.txt" "$review_dir/sufficiency.html"
python -m evaluations.benchmark_report "$review_dir/responses.json" "$review_dir/decisions.json" \
  "$review_dir/operations.json" "$review_dir/seed.txt"
```

Open each HTML file locally to use its rubric and download a JSON rating. Share only the assigned HTML packet with a reviewer. Keep the private seed and response bundle coordinator-only. Import downloaded ratings with `python -m evaluations.benchmark_review import "$review_dir/responses.json" "$review_dir/seed.txt" <rating-files>`. Rehearsal imports retain their fixture provenance. For a measured packet, supply `--verified-artifact-digest` from the independent verifier who checked the live run and the response artifact. The digest binds the export and import to that artifact. See the [study design for review](study-design.md).

The sufficiency form presents the context and intended action. Reviewers choose whether a grounded response is possible, clarification is needed, or the label is unknown. Import those labels with `python -m evaluations.benchmark_calibration import "$review_dir/decisions.json" "$review_dir/seed.txt" <label-files>`. Pass the independent verifier's decision artifact digest for measured calibration.

The combined report accepts `--ratings` and `--labels` once per downloaded review file. For measured runs, provide the independent verifier's `--verified-responses-digest`, `--verified-decisions-digest` and `--verified-operations-digest`. `billing.by_stage_and_task` groups provider attempts by arm or reversed decision probe, task and call kind (`openai` generation or `typesafe/zdr` decision via OpenRouter). It charges the shared C decision once, under C. An unconfirmed attempt leaves its group's confirmed cost unknown alongside known charges. Earlier operation files without per-call attribution and offline rehearsals report no allocation. The report keeps missing labels and per-stage CLI latency separate. The holdout diagnostic and full product acceptance keep their own criteria.

Check `review_coverage` before interpreting preferences. It counts planned and rateable presentations per pass, how many have ratings from at least two distinct reviewer IDs, and how many case pairs the same reviewer saw in both orientations. It prints aggregate counts only. The coordinator verifies reviewer identities and checks these counts against the study design.

`primary_preference_diagnostic` adds the one-sided exact sign-test p-value and the Bonferroni-adjusted p-value for B>A, C>B and D>C. A case enters a comparison when both orientations have at least two original reviewer IDs and those sets are disjoint. The diagnostic counts one aligned decisive preference per eligible case. Ties, order reversals and unresolved ratings stay outside that denominator. The values are decimal strings, with null when no eligible case is decisive. Case independence and reviewer identities still need verification for measured interpretation. Exploratory pairs and slices retain their descriptive summaries.

`preference_interval` describes the second arm's win share among decisive cases in a comparison or slice. Each case contributes at most once after combining the two orientations. The 95% Wilson interval assumes independent cases and is descriptive. Ties, order flips, unresolved conflicting votes and missing ratings stay visible outside the decisive denominator. Preserve original ratings and adjudicate conflicts under the frozen rubric before using results for a decision. [NIST interval method](https://www.itl.nist.gov/div898/handbook/prc/section2/prc241.htm)

Freeze the original rating files before exporting adjudication packets. Add `--adjudicate-from <rating-file>` for each original submission to the existing `benchmark_review export` command. The packet shows only conflicting pairs from that pass and hides the prior votes. Assign it to a reviewer who saw neither orientation of those pairs. If both orientations need adjudication, use distinct reviewers. Supply the downloaded JSON with `--adjudications <file>` on `benchmark_review import` or `benchmark_report`, alongside the exact original ratings. Any change to the original files requires a new adjudication packet. The report keeps original agreement and rubric scores. An adjudicator can resolve the preference or leave it unknown, and any new safety flags are retained either way.

## Local Agent change diagnostic

Run the frozen diagnostic against a Mac with Apple Foundation Models available. The command uses only the diagnostic fixtures and actions from the existing smoke and development splits. The U12 holdout is never sent to the model.

```sh
python -m evaluations.agent_improvement plan
python -m evaluations.agent_improvement run
```

The baseline uses the iOS screenshot assistant instructions and the same structured reply shape. The diagnostic uses greedy decoding and fresh on-device sessions. It compares paired outputs against fixed behavioral checks and aggregates failure categories, including unsolicited drafts, unsupported claims, uncertainty and missing next steps. It can retry one focused change from the development findings. A development winner must also improve on the untouched diagnostic confirmation split without adding failures. A tie or regression retains the baseline. An `incomplete` confirmation also retains the baseline and records that some paired results are missing. The report contains case IDs and check results without prompts or model answers. Research findings do not confer product activation or satisfy release gates.

## OpenRouter baseline pilot

`python -m evaluations.openrouter_pilot` prints the frozen three-case baseline plan without reading account credentials or sending a request. A live pilot requires approval for up to three calls under US$0.02, the effective retention confirmation, and `--approval-id <recorded-uuid> --confirm-budget-and-retention`. Its exclusive local marker prevents reuse. Requests stop if usage is unavailable or a reported charge exceeds its estimate. This pilot checks output shape and records per-case costs and local execution time for Reply, Understand and Review. It yields no human comparison or user-facing latency evidence.

## Collect an authorized study partition

Use `python -m evaluations.openrouter_study plan-decision` to inspect the optional single-request Decisions diagnostic. It uses the first development decision request and exercises the same provider and billing verification as the full study. Its estimated inference ceiling is US$0.000172032. After a separate approval, run it with a new private destination and a bounded study key:

```sh
python -m evaluations.openrouter_study run-decision "$new_private_directory" \
  --approval-id "$approved_uuid" --approved-plan-digest "$approved_digest" \
  --max-usd "$approved_ceiling" --retention-confirmed
```

`decision-probe.json` records the result and reconciled billing status. The diagnostic sends no generation prompt or skill, and makes at most one Decisions request and one read-only receipt lookup. It sends no holdout cases and produces no artifacts for paired evaluation.

`python -m evaluations.openrouter_study plan dev` prints the exact plan and estimated cost for the development split without reading credentials. The authorized `run` requires the plan's digest, an approval ID and the approved USD ceiling. Confirm the effective retention rules and synthetic candidate skill use before sending. Use a study key with a non-resetting provider limit within the approved ceiling that counts BYOK toward the limit. The requests also validate managed billing in their responses. Set `OPENROUTER_STUDY_API_KEY` when using a separate key. Reserve a new private output directory outside this repository.

```sh
python -m evaluations.openrouter_study run dev "$new_private_directory" \
  --approval-id "$approved_uuid" --approved-plan-digest "$approved_digest" \
  --max-usd "$approved_ceiling" --retention-confirmed --skill-preview-approved
```

The holdout additionally requires `--holdout-approved` for its exact plan. The private folder contains the responses, rotated decisions and redacted operation receipts. Inspect the receipts before requesting independent verification of all three artifact digests. The recorded timings cover CLI execution. Device latency requires its own measurement.

OpenRouter can omit `is_byok` from a Decisions response. The study makes one read-only metadata request for the returned decision ID in that case. It requires the same decision, model, provider and charge, plus explicit proof of managed billing. The lookup shares the Decisions deadline and is included in CLI stage timings. If metadata is delayed or cannot confirm the charge, the study keeps the amount unknown and stops further inference. The live behavior for the project key still needs verification. [Decisions response schema](https://openrouter.ai/docs/api/api-reference/alphadecisions/submit-a-decisions-request) · [Usage metadata](https://openrouter.ai/docs/api/api-reference/generations/get-generation)
