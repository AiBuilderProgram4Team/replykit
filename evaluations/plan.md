# Evaluation plan
Baseline A single LLM structured; B LLM + approved skills; C B + decision provider; D adaptive routing. Compare identical context and intent, paired randomized blind ratings, holdout separated by scenario/contact (synthetic personas), no use of holdout to optimize. Freeze provider revision, prompts, skill version, rubric, token budget; log only aggregate metrics. For decision compare OpenRouter Jev, other permitted models, AnyJev/Tacit and LLM; test option rotations and calibration against human labels (Brier/ECE for labeled discrete questions, coverage vs error with abstention). No actual affection/success probability. Use explicit outcome evidence and multiple possible interpretations. Record sample count, confidence interval and inter-rater agreement; adjudicate disagreements. For generation score intent alignment, context grounding, authenticity, clarity, boundary respect, tradeoff usefulness; human blind preference, no arbitrary global rank. Protect subgroup slices (zh-TW, English, sarcasm, conflict, group/unknown speaker, ambiguous/no response). Latency P50/P95 from user action to usable output; identify device, network, cold/warm, retries; report cost by provider and route. Candidate release if improves target with no unacceptable protected regression, all deterministic gates pass, independent approval. Freeze thresholds before experiments; sample fixtures not benchmark.

## Full-product evaluation

[U38](../units/U38.md) adds comparative studies to the existing [locked benchmark](benchmark-lock.json). Each study records the cohort, split digest, case purpose, rater criteria, candidate configuration, provider revisions, and analysis plan before collection. Link the current rubric revision and register any additional labeling rules, tolerances, and sample-size assumptions. Keep development cases out of held-out comparisons. Preserve the existing U12 lock and [release gates](release-gates.json).

- Cover Traditional Chinese and English across everyday, deep, workplace, boundary-setting, conflict, relationship, group, incomplete-context, adversarial, and cross-cultural cases.
- Record the origin of each case as synthetic, regression, adversarial, held-out, human-labeled, or private personalization as applicable. Keep private cases and their outputs in an authorized, access-controlled lane. Use synthetic cases in shareable development fixtures.
- Compare the same allowed cases and intents across plain LLM, LLM with skills, LLM with decision models, and adaptive routing. Use paired comparisons with one feature removed to measure the contribution of memory, relationship modeling, and evolution. Freeze the other inputs and report any differences.
- Pair blinded outputs and randomize presentation order. Record option rotation, reviewer agreement, disagreements, adjudication, and rank reversals. An LLM judge may offer independent diagnostics. Use independent human labels for quality and outcome acceptance.

### Measures and evidence

Use the [communication rubric](rubrics/communication.json) for the established dimensions and the [full-product supplement](rubrics/full-product.json) for the candidate reporting measures. Freeze the approved evaluator revision, sample and tolerances before collection.

| Measure | Evidence |
|---|---|
| Intent alignment, context grounding, authenticity | Per-case blinded ratings tied to the scoped input, intent, and exact output. Record unsupported claims separately. |
| Strategy diversity and uncertainty handling | Compare feasible distinct strategies and score how each run handles missing context and abstention. Calibrate discrete decisions against independently labeled cases. |
| Human preference and outcome agreement | Report paired preferences, reviewer agreement, adjudication, and denominators. Use confirmed outgoing messages and matched observed reactions for outcome labeling. Keep unknown, ambiguous, and missing results visible. |
| Protected slices and skill regression | Compare approved versions against the frozen baseline. Report the slice size, uncertainty, safety failures, and any pre-registered tolerance violations. |
| Privacy compliance | Record deterministic scope, consent, expiry, egress, logging, and deletion checks. An observed violation blocks acceptance regardless of the quality score. |
| Latency and cost | Report eligible attempts, failed and cancelled attempts, calls, confirmed charges, and available latency percentiles. Identify timing boundaries, device or host, model and route, and cold or warm conditions. |

Link redacted runs and independent verification in `evidence/U38.md`. Reports identify rehearsal and measured evidence explicitly. New thresholds require a defined measurement and an approved analysis before held-out collection. Any change to an established threshold follows the ADR and Product Owner approval process.

## External agent evaluation

[U49](../units/U49.md) separates an external agent's native behavior, prompt, skills and Core access, then compares standalone ReplyKit on the same authorized scenario and intent. Freeze provider and agent revisions along with the augmented capability for each arm. Trace reviewed Core outputs to the same contracts and permissions across integrations. A live Muse cohort depends on its own connector evidence.

Run `python -m evaluations.external_agent_evaluation rehearse` for the five-arm schedule and four one-factor removal comparisons. It uses only the smoke and development fixtures for pair assignments. The report includes the existing input freeze and its own plan digest. Measured values are null, provider calls and human labels are zero, and the report cannot satisfy privacy or release acceptance. `python -m evaluations.external_agent_evaluation check-ready` lists the remaining live evidence.

Use the [external agent rubric](rubrics/external-agent.json) with the shared communication rubric. Run blinded, counterbalanced held-out comparisons and track agreement, privacy gates, latency, costs and UX friction for each provider and surface. Test feature removals against a fixed Core configuration. For longitudinal claims, separate time windows, report clustering and attrition and establish an approved analysis before collecting follow-ups.
