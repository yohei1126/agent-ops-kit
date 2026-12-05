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

The order is the consumer's data, not kit text. A consumer lists the entries
of its `coding` lane in its agent config (`AGENT_OPS_KIT_CONFIG`, shaped like
[`templates/agent-config.example.json`](../templates/agent-config.example.json)),
and `scripts/agent-launch.sh` takes the first entry that is launchable, so
moving an entry changes the priority without touching kit. Kit ships launchers
for these kinds of entry:

- **`agy`** (Claude or Gemini pools), on the workstation. It is the only coding
  lane that stays there; a seat is bot-launchable only when its config says
  `who_can_launch: bot`.
- **OpenCode**, on the box, within the capacity of the consumer's plan (see
  [`opencode-thrift.md`](opencode-thrift.md)).
- **Command Code**, on the box like OpenCode, through the
  `scripts/agents/goat` adapter. The official CLI always runs with
  `--no-auto-update`, and the credential is injected by the environment.
- **Fireworks**, a pay-per-use entry, through
  [`scripts/fireworks-flex.sh`](../scripts/fireworks-flex.sh) for one-shot
  calls. Whether to use a pay-per-use entry at all, where it sits in the order,
  and how much balance may sit behind it are the consumer's decisions. A
  consumer that wants a hard ceiling can fund the provider account with a
  prepaid balance and leave automatic top-up off, so the balance is the cap;
  that setting lives at the provider, not in kit.

Fall through only when the earlier entry is exhausted or unavailable. Record the
lane used in the job `SUMMARY` so the weekly digest can report allocation (see
[weekly progress cost section](tooling-and-cost.md#weekly-progress-cost-section)).

## Fireworks Flex launcher

`scripts/fireworks-flex.sh` is a mechanism, not a policy:

- It prefers a Flex router when the model has one (the default model id is a
  Flex router; `--model` or `FIREWORKS_MODEL` overrides it).
- It sends `reasoning_effort` as `none`, because a thinking model otherwise
  spends the whole output cap on reasoning and returns empty content. An empty
  answer or `finish_reason=length` exits non-zero and writes nothing.
- Send only text that may leave for a third-party provider. The launcher
  refuses input and answers that match the secret patterns in `policy/rules`.
- It needs `FIREWORKS_API_KEY` in the environment and never prints it.

## Related lanes

- Japanese article writing: [`docs/zenn-ja-writing-lane.md`](zenn-ja-writing-lane.md)
- OpenCode job shape: [`docs/opencode-thrift.md`](opencode-thrift.md)
