# Evaluation

The evaluation lock binds the synthetic smoke, development and held-out cases to the communication rubric. Holdout inputs stay reserved for the blinded comparison. The current holdout has no human labels.

Run the offline rehearsal from the repository root after activating the locked Python environment.

```sh
python -m evaluations.benchmark rehearse
python -m evaluations.benchmark check-ready
```

`rehearse` uses the smoke and development cases, deterministic fixture ratings and mock operation records. It checks the A/B/C/D pairing, aggregation, decision scoring and reporting with zero model calls. The output identifies the records as `synthetic_rehearsal`.

`check-ready` reports the frozen inputs and exits nonzero while benchmark evidence is missing. A live comparison needs approved endpoints and verified account retention, pre-specified sample size and regression thresholds, authorized runs for all four variants, and human ratings of blinded outputs. Bind each rating to the frozen inputs, exact response artifacts and run configuration. Keep ratings and response artifacts outside the repository. Report aggregate results with the frozen rubric revision, paired uncertainty, subgroup and order effects, decision coverage and calibration, p50/p95, errors and cost. Release approval follows the [release gates](release-gates.json).
