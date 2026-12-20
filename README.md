# Grok Bot and multi-agent operations practices

Practical ops hygiene for operators who run several specialized AI assistants
(sidebar bots) and want lower token cost, clearer handoffs, and less chaos.

Alongside the docs, the repository ships a runnable operations kit.
`scripts/` holds shell tooling that launches and collects external coding
agents, runs repository gates and tallies, and supports Worker deploys.
`.github/workflows/` holds CI workflows and a reusable `workflow_call`
Worker deploy workflow a consumer pins to a commit and calls from its own
repository. `templates/` holds copy-ready starter files and examples, and
`policy/` holds the gate rule data in `rules` and its test cases in `cases`.

The kit is not an Agent Skills `SKILL.md` pack and does not ship runnable
agents. The scripts launch and govern external coding agents that an
operator installs separately.

## Who this is for

Operators who:

- keep long-lived domain bots for ongoing areas of work
- start short-lived chats or cloud coding agents for one-off tasks
- care about billing and usage discipline and durable shared notes

## What the repo contains

- [`docs/shared-rules.md`](docs/shared-rules.md) holds the living shared
  rules. They cover where ops rules live (shared durable notes and this repo,
  not Agent Skills), when to create bots, talking to the responsible bot,
  group rooms, fresh cloud coding agents versus document workers, priorities
  and cross-domain signals, decisions, Drive weekly Doc as the weekly progress
  source of truth with optional status files, human tasks in the task app,
  agent jobs in the private job hub, schedules in the calendar, deliverables
  and publishing, issue-first coding, cost and ops proposals, retiring finished
  bots, preferring public repositories, archiving unused repositories,
  storing secrets in 1Password, and operator chat voice in Japanese and English.
- [`docs/secrets-local-injection.md`](docs/secrets-local-injection.md) covers Mac LLM API-key injection with `op run`.
- [`docs/tooling-and-cost.md`](docs/tooling-and-cost.md) covers how to split
  work across Grok Bot, Cursor (IDE, cloud coding agents, and local CLI),
  Antigravity (`agy` CLI and Remote Control), the local workstation, and
  GitHub Actions CI to stay within plan pools, how to enforce on-demand hard
  stops, how to keep CI lean, how to minimize cloud token spend, how to route
  and saturate local workstation compute, how to audit monthly spend with dual
  attribution and overnight routine checks, and how to propose spend caps, lane
  shifts, and routine timing changes.
- [`docs/cast-and-routing.md`](docs/cast-and-routing.md) maps the full cast
  across actors, tools, and execution environments, clarifies daily commander
  versus progress bot roles (with Drive weekly Docs as the progress source of
  truth and status files as optional auxiliary notes), defines who assigns work
  to whom over which named channel, separates human tasks in the task app from
  bot jobs in a private job hub with handoff visibility conventions, defines
  assign-and-accept boundaries with event-driven completion, and provides a
  pre-launch routing checklist that includes card-style confirmation for heavy
  launches.
- [`docs/workstation-handoffs.md`](docs/workstation-handoffs.md) covers how to
  prepare a registered workstation, enforce fixed checkout roots (`~/agy-work`
  for `agy` and `~/agent-work` for local `agent`) and cloud-versus-local coding
  routing, wire Grok Bot to Antigravity CLI (`agy`, defaulting to Gemini 4
  Carbon with Grok docs drafting exception-only) and the local Cursor Agent CLI
  (`agent` or `cursor-agent`), structure self-contained briefs, and enforce
  one-writer parallel-execution controls (including
  [plan-limited `agy` discipline](docs/workstation-handoffs.md#plan-limited-agy)
  and the phase-batched wrapper scripts in
  [`scripts/README.md`](scripts/README.md)).
- [`docs/launch-approvals-and-collection.md`](docs/launch-approvals-and-collection.md)
  covers launch approvals and handoff collection: operator choice cards instead
  of growing Allow lists, narrow permission scopes, approval-prompt reduction,
  soft-deny stop rules, and thin one-shell result collection.
- [`docs/youtube-publish-media.md`](docs/youtube-publish-media.md) defines
  asset rules and an operator checklist for YouTube video publication,
  enforcing Content ID clearance and noting that stock-site licenses do not
  guarantee safe YouTube audio or visual tracks.
- [`docs/knowledge-base-ingest.md`](docs/knowledge-base-ingest.md) describes
  a platform-neutral workflow for turning shared links, inbox files,
  meeting notes, and bookmarks into source summaries, then updating
  insight notes on a schedule the operator sets.
- [`docs/monthly-audit.md`](docs/monthly-audit.md) is the checklist for the
  monthly ops cycle: review usage across LLM subscriptions and GitHub Actions,
  routines, idle bots, rule drift, and cross-bot practice; open the
  monthly-audit PR; after that PR merges, update the operator's private shared
  assistant notes; tag one `YYMMDD` GitHub Release for the cycle (not for
  mid-cycle PRs).
- [`docs/security-audit-lanes.md`](docs/security-audit-lanes.md) encodes the
  operator routing for security audits, enforcing partial `agy` rules where
  weekly threat news prose and post-audit summaries use `agy` while the audit
  body, live infrastructure defense, and credential handling stay off `agy`.
- [`docs/work-graph/README.md`](docs/work-graph/README.md) describes an optional read-only work-graph script.
- [`docs/goat-adapter.md`](docs/goat-adapter.md) records why the Command Code
  (Pro plan) adapter defaults to patch mode and when write mode is allowed.
- [`docs/event-stream.md`](docs/event-stream.md) defines the v1 NDJSON event
  record schema and job-state projection for agent, runner, and model-check
  interactions.
- [`scripts/cursor-agent-footer.sh`](scripts/cursor-agent-footer.sh) strips the
  Cursor cloud-agent markers, footer, and self `Co-authored-by` trailer from
  pull request bodies and commit messages; CI fails a pull request that carries
  them.
- [`docs/lane-tally.md`](docs/lane-tally.md) explains the machine tally of
  recommended versus actual lane per merged pull request, so a RETRO does not
  need lane lines.
- [`docs/box-auto.md`](docs/box-auto.md) covers the read-only `box-auto`
  triage CLI: a deterministic off-peak and availability gate, one
  `gemini-decision-2` Decisions API request, low-confidence and high-risk
  fallbacks, and mocked-response unit tests.
- [`docs/worker-deploy.md`](docs/worker-deploy.md) covers the shared Worker
  deploy path: the reusable `workflow_call` workflow a consumer pins, the local
  script, scoped token and environment setup, the optional smoke and rate-limit
  hooks, concurrency, and rollback.
- [`docs/rust-verification.md`](docs/rust-verification.md) covers the reusable
  `workflow_call` workflow for Rust repositories: default gates (rustfmt, clippy,
  type check, unsafe scan, tests), opt-in proptest, Miri, and mutation testing,
  and the fail-closed verdict job.
- [`docs/python-verification.md`](docs/python-verification.md) covers the reusable
  `workflow_call` workflow for Python repositories: default gates (ruff format and
  lint, strict mypy, pytest), opt-in Hypothesis and mutmut mutation testing, and
  the fail-closed verdict job.
- [`docs/go-verification.md`](docs/go-verification.md) covers the reusable
  `workflow_call` workflow for Go repositories: default gates (gofmt, go vet,
  strict golangci-lint, race-checked tests), opt-in fuzzing, rapid property
  tests, and mutation testing, and the fail-closed verdict job.
- [`docs/ts-verification.md`](docs/ts-verification.md) covers the reusable
  `workflow_call` workflow for TypeScript and JavaScript repositories: strict type
  checking, lint and format scripts, tests, opt-in fast-check properties and
  Stryker mutation testing, and the fail-closed verdict job.
- [`CONTRIBUTING.md`](CONTRIBUTING.md) holds all contribution rules: how to
  propose changes by pull request, the English prose review every PR needs,
  and the generic-examples policy.
- [`AGENTS.md`](AGENTS.md) points coding agents and bots at `CONTRIBUTING.md`
  and states the topic-file and 500-line split rule for `docs/`.
- [`templates/loop-intake/ISSUE.md`](templates/loop-intake/ISSUE.md) and
  [`docs/loop-intake-issue.md`](docs/loop-intake-issue.md) define the
  target-repository Issue contract (`Why` and `Done when`, no `How`) and the
  `--check loop-intake` gate for Issues entering the unattended loop.
- [`templates/agent-task-issue.md`](templates/agent-task-issue.md) and
  [`scripts/agent-task-issue.sh`](scripts/agent-task-issue.sh) prepare a
  coding-agent task as a GitHub Issue, the single spec before any agent
  works on it. For `agy`, the issue is the hand-off; a bot launches `agy` only
  through `scripts/agent-launch.sh` for a seat configured `who_can_launch: bot`.
- [`templates/agent-ops-hub/`](templates/agent-ops-hub/README.md) holds
  scrubbed public templates for a private job hub: a Worker webhook relay, a
  Mac launcher pattern, and label, secrets, and GitHub App stubs. It carries
  placeholders only, never live values.
- [`templates/workers-do-rate-limiter/`](templates/workers-do-rate-limiter/README.md)
  holds a copy-paste Durable Object fixed-window rate limiter, a Wrangler
  binding and migration snippet, and a note on measuring Workers Rate Limiting
  bindings that can report success without enforcing.

## How to use it

1. Read [`docs/shared-rules.md`](docs/shared-rules.md) and adapt the patterns
   to your workspace.
2. Point your bots (or a short operator note) at the rules that matter for
   your setup. Cross-bot ops rules live in shared durable notes, this repo, or
   both. Do not store them as Agent Skills. Reserve Agent Skills for reusable
   procedures many bots share, such as writing style or platform posting
   workflows. Do not copy personal details into bot prompts.
3. Run [`docs/monthly-audit.md`](docs/monthly-audit.md) once a month. A
   cost/ops bot or the audit proposes cleanups. The operator chooses what to
   apply, merges the monthly-audit PR, updates private shared assistant notes,
   and tags one `YYMMDD` GitHub Release for that cycle. Mid-cycle docs PRs do
   not get a release tag. Bots cannot delete sidebar bots or rooms.
4. Suggest generalized improvements by pull request. Read and follow
   [`CONTRIBUTING.md`](CONTRIBUTING.md) first. It holds every contribution
   rule, including the English prose review each PR needs.

## Markdown linting

This repository uses
[markdownlint-cli2](https://github.com/DavidAnson/markdownlint-cli2) to check
Markdown formatting. The configuration is in `.markdownlint-cli2.yaml`. CI runs
the same checks on pull requests and on pushes to `main` (see
`.github/workflows/markdown.yml`).

To lint locally with the version CI uses:

```bash
npx --yes markdownlint-cli2@0.23.2
```

## License

Licensed under the [Apache License 2.0](LICENSE).

## Lane and cost topic docs

- [`docs/agy-quota-and-coding-lanes.md`](docs/agy-quota-and-coding-lanes.md):
  `agy` quota groups and coding lane order.
- [`docs/zenn-ja-writing-lane.md`](docs/zenn-ja-writing-lane.md): Japanese
  article writing with one `write_file`-only Flash launch.
- [`docs/opencode-thrift.md`](docs/opencode-thrift.md): OpenCode job shape and
  no-poll rules.
- [`docs/tooling-and-cost.md`](docs/tooling-and-cost.md#weekly-progress-cost-section):
  weekly progress cost section.
- [`docs/dev-loop-rules.md`](docs/dev-loop-rules.md): planning, review gate,
  verification, and deploy rules.
