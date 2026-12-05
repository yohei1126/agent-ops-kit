# Antigravity quota groups and coding lane order

Route each job to the `agy` quota group that matches its work type, and spend
spare headroom before it expires unused. When coding, follow the lane order
below.

Related: [`docs/tooling-and-cost.md`](tooling-and-cost.md),
[`docs/workstation-handoffs.md`](workstation-handoffs.md),
[`docs/shared-rules.md`](shared-rules.md).

## Route by quota group

`agy` exposes two separate model pools. Each pool has its own weekly and
5-hour limits, so exhausting one does not drain the other.

| Pool | Models | Route here |
| --- | --- | --- |
| Gemini | Gemini 4 Neon, Carbon, and Hydrogen, plus models still in `agy` until 2026-11-30 (Gemini 4 Argon and Gemini 3.8 Flash) | Docs, multimodal work, and high-judgment tasks. The review and docs launchers default to Gemini 4 Carbon (`gemini-4-carbon-medium`) |
| Third-party | Claude Opus and Claude Sonnet, plus the GPT-OSS pool (GPT-OSS leaves `agy` on 2026-11-30) | Code changes, refactors, test fixes, review of diffs |

Gemini 4 Argon is not an independent pool. In `agy` it shares the general
Gemini quota, and Antigravity removes it on 2026-11-30 (see
[Choose a model](https://antigravity.google/docs/models/)). Unattended model
checks stay on `gemini-4-argon` through the Gemini API Batch runner, which a
scheduled routine on the box runs (the repository workflow for it only tests
the script with a fake `curl`; see
[`scripts/README.md`](../scripts/README.md)). That
setting is separate from the `agy` review launcher and is unchanged.

Rules:

- Pick the pool from the job type, not from which model name is familiar.
- Prefer spare headroom over idle. If a pool has unused weekly capacity close to
  its reset, shift eligible work onto it instead of letting it expire.
- Do not move docs work onto the coding pool or coding work onto the docs pool
  only to save one launch. Cross-pool moves are for spare headroom.
- Use Carbon in `agy` for high-judgment review. Do not treat Argon as a
  separate reserve or as the `agy` review default.

## Coding lane order

Use the first lane that has capacity, then fall through.

1. **`agy` Claude pool.** Start here for coding while the pool has headroom.
2. **OpenCode on its included plan capacity.** Use the plan until its quota is
   spent; the plan is a subscription, so no extra capacity is bought for it.
3. **Command Code (Pro plan) on the box.** Run the official CLI on the box,
   like OpenCode, through the `scripts/agents/goat` adapter with the pinned
   lane models for ordinary coding. The CLI always runs with
   `--no-auto-update`, and the credential is injected by the environment.
   `agy` is the only coding lane that stays on the workstation.
4. **Fireworks, the last resort.** See
   [Fireworks as the last resort](#fireworks-as-the-last-resort).

Fall through only when the earlier lane is exhausted or unavailable. Cursor
cloud coding agents are not a step in this order: they share quota with chat,
so use them for small tasks the operator names. Record the lane used in the job `SUMMARY`
so the weekly digest can report allocation (see
[weekly progress cost section](tooling-and-cost.md#weekly-progress-cost-section)).

## Fireworks as the last resort

When OpenCode, Command Code, the Google AI Pro perks (Gemini Batch and the
like) and the `agy` quotas are all exhausted, continue any work on Fireworks,
coding included, instead of stopping.

- The maintainer buys a small prepaid balance personally. Auto Reload stays off,
  so the balance is the spend cap. A bot never buys credit and never turns
  Auto Reload on.
- Prefer a Flex router when the model has one. Use
  [`scripts/fireworks-flex.sh`](../scripts/fireworks-flex.sh) for one-shot
  model checks and summaries. It sends `reasoning_effort` as `none`, because a
  thinking model otherwise spends the whole output cap on reasoning and
  returns empty content. An empty answer or `finish_reason=length` exits
  non-zero and writes nothing.
- Send only text that may leave for a third-party provider. The launcher
  refuses input and answers that match the secret patterns in `policy/rules`.
- Record the lane and the model in the job `SUMMARY`, as for every other lane.

## Related lanes

- Japanese article writing: [`docs/zenn-ja-writing-lane.md`](zenn-ja-writing-lane.md)
- OpenCode job shape: [`docs/opencode-thrift.md`](opencode-thrift.md)
