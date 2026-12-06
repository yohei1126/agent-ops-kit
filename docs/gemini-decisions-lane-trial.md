# Gemini Decisions API lane-selection trial

Use `gemini-decision-1` on the Gemini Decisions API (`POST /v1beta/decisions`)
with a confidence threshold of `0.70` to route kit lane selection without
free-text parsing. Ask the maintainer when confidence falls below `0.70`.

Go/no-go recommendation: **Go** for lane routing with the `0.70` escalation
gate, after a held-out check of that threshold. Accuracy on `review` and
`security-review` is not measured yet.

## Official pricing

Google prices `gemini-decision-1` at **$0.10 per 1M input tokens** and **$0 for
output tokens** (`total_output_tokens` is always `0`). Batch API, context
caching, Flex, and Priority inference are not supported, so every request is
billed at the standard input rate.

Official sources:

- [Gemini Developer API pricing](https://aistudio.google.com/docs/pricing)
- [Gemini Decisions API launch post](https://blog.google/innovation-and-ai/technology/developers-tools/gemini-decisions-api/)
- [Decisions API reference](https://aistudio.google.com/docs/decisions-api)

## Trial method and sample

[`scripts/gemini-decisions-lane-trial.sh`](../scripts/gemini-decisions-lane-trial.sh)
evaluated 30 historical public lane decisions from
[`samples.jsonl`](../scripts/tests/fixtures/gemini-decisions-lane/samples.jsonl)
(20 `coding`, 7 `docs`, 2 `review`, 1 `security-review`) and compared the
returned `choice` against each item's recorded lane. Per-sample outputs are
saved in
[`results.jsonl`](../scripts/tests/fixtures/gemini-decisions-lane/results.jsonl).

The `review` (2 samples) and `security-review` (1 sample) counts are too
small to measure accuracy on those lanes.

## Measured results

- **Agreement rate**: `28/30` (`93.3%`) against the recorded lanes. An
  always-`coding` baseline on this set would be `20/30` (`66.7%`).
- **Confidence distribution**: min `0.3388`, p25 `0.7853`, median `0.9150`,
  p75 `0.9692`, max `0.9893`.
- **Confidence buckets**: `<0.50`: 2, `0.50-0.69`: 1, `0.70-0.84`: 5,
  `>=0.85`: 22.
- **Token usage (30 calls)**: `9,403` input tokens (`313.4` avg/call), `0`
  output tokens, `$0.000940` total trial input cost.

## Confidence threshold and escalation

The **`0.70`** threshold was chosen on these same 30 samples, so the `27/27`
(`100.0%`) agreement above `0.70` is not a held-out result. Re-check the
threshold on newer Issues that were not in this sample before adopting it
for routing.

On this trial set, all three samples below `0.70` (`0.3388`, `0.4905`, and
one `0.50-0.69` case) included both disagreements (`kit-issue-140` at
`0.3388` and `kit-pr-163` at `0.4905`). Routing `confidence < 0.70` to the
maintainer keeps automated lane selection error-free on the trial set while
escalating only 10% of tasks.

## Reproduce offline

Run the deterministic mock test suite without network access or an API key:

```bash
bash scripts/tests/test_gemini_decisions_lane_trial.sh
```
