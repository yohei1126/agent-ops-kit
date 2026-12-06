# Event stream schema and local projection

Agent, runner, and model-check traces are scattered across chat, pull request
comments, local logs, and quota dashboards. Recording those interactions as one
versioned NDJSON event stream lets the maintainer see who is doing what, run
durations, and token cost in one place without scraping chat transcripts or
maintaining a second job store.

The public kit holds the schema, validating client, and read-only view. Private
records, budgets, and credentials stay in the maintainer's private job hub.

## Schema version 1

Every record is one JSON object on one line (NDJSON), defined in
[`templates/event-record.schema.json`](../templates/event-record.schema.json).
Records contain no free-text fields, reject unknown top-level keys, and reject
any secret-shaped string (including GitHub token prefixes, provider keys, AWS
key prefixes, Slack prefixes, PEM headers, and Bearer values) without echoing
the rejected value.

| Field | Required | Type | Constraints |
| --- | --- | --- | --- |
| `v` | yes | integer | Must equal `1` |
| `id` | yes | string | Unique id, 1 to 128 chars, `[A-Za-z0-9._:/-]+` |
| `ts` | yes | string | UTC `YYYY-MM-DDTHH:MM:SSZ` |
| `kind` | yes | string | One of the 13 fixed event kinds below |
| `actor` | yes | string | 1 to 64 chars, `[A-Za-z0-9._:/-]+` |
| `host` | yes | string | 1 to 128 chars, `[A-Za-z0-9._:/-]+` |
| `job` | no | string | 1 to 128 chars, `[A-Za-z0-9._:/-]+` |
| `lane` | no | string | 1 to 64 chars, `[A-Za-z0-9._:/-]+` |
| `agent` | no | string | 1 to 64 chars, `[A-Za-z0-9._:/-]+` |
| `model` | no | string | 1 to 128 chars, `[A-Za-z0-9._:/-]+` |
| `repo` | no | string | `owner/name`, 3 to 140 chars, `[A-Za-z0-9._-]+/[A-Za-z0-9._-]+` |
| `issue` | no | integer | `>= 1` |
| `pr` | no | integer | `>= 1` |
| `head` | no | string | 7 to 40 hexadecimal characters |
| `outcome` | no | string | `ok`, `failed`, `stopped`, or `stale` |
| `reason` | no | string | One value from the fixed reason list below |
| `duration_s` | no | integer | `>= 0` |
| `usage` | no | object | Optional token counts and paired cost/currency |

### Usage sub-fields

The `usage` object rejects unknown keys and requires `cost` and `currency` to
appear together.

| Sub-field | Type | Constraints |
| --- | --- | --- |
| `input_tokens` | integer | `>= 0` |
| `output_tokens` | integer | `>= 0` |
| `cost` | number | `>= 0`; requires `currency` |
| `currency` | string | Three uppercase ASCII letters (`^[A-Z]{3}$`); requires `cost` |

### Allowed event kinds

- `job.queued`, `job.claimed`, `job.started`, `job.heartbeat`, `job.finished`,
  `job.stopped`: job lifecycle transitions written by scripts from observed facts.
- `pr.opened`: pull request creation tied to a job or repository.
- `gate.result`: deterministic gate outcome (`ok` or `failed` with optional
  `reason`).
- `model_check.posted`: model check posted on a pull request.
- `notify.sent`: outbound notification emitted after a state change.
- `handoff.opened`, `handoff.accepted`, `handoff.done`: structured handoffs
  between bots or between a bot and the maintainer, carrying status without
  chat content.

### Fixed reason values

`ci-failed`, `budget-limit`, `auth`, `timeout`, `scope-gate`,
`workflow-push-denied`, `model-check-missing`, `unclaimed`, `soft-deny`,
`rate-limit`, `stale-heartbeat`, `cancelled`, `provider-error`, `merge-conflict`.

## Job-state projection

The job-state fields (`agent`, `task`, `state`, `waiting_on`, `last_report`,
`pr`, `updated_at`) are projected directly from the ordered event stream for
each `job` rather than stored in a second database.

| Job-state field | Projected from |
| --- | --- |
| `agent` | Latest non-empty `agent` field, falling back to `actor` |
| `task` | `job` identifier (paired with `repo` and `issue` when present) |
| `state` | Derived from the latest lifecycle, gate, or handoff event, plus heartbeat staleness |
| `waiting_on` | Set to `lane` (or `runner`) on `job.queued`, set to `agent` or `lane` on `handoff.opened`, cleared on claim, start, heartbeat, or completion |
| `last_report` | Latest event `kind` (with `outcome` when present) |
| `pr` | Latest non-empty `pr` integer |
| `updated_at` | Timestamp `ts` of the latest event for that `job` |

Open jobs group into five states in the read-only view:

- `working`: active jobs after `job.claimed`, `job.started`, `job.heartbeat`, or
  `handoff.accepted` whose last heartbeat is within the staleness threshold.
- `waiting_on`: queued jobs (`job.queued`) or handoffs awaiting another bot or
  lane (`handoff.opened`).
- `needs_you`: jobs stopped for maintainer action (`job.stopped` with
  `outcome=stopped` or action reasons such as `auth`, `soft-deny`, `scope-gate`,
  `workflow-push-denied`, `budget-limit`, or `model-check-missing`) or handoffs
  targeting `maintainer`.
- `failed`: jobs with `outcome=failed` on `job.stopped`, `job.finished`,
  `handoff.done`, or `gate.result`.
- `stale`: jobs with `outcome=stale` or `working` jobs whose last heartbeat
  exceeds the staleness threshold.

Jobs ending in `job.finished` with `outcome=ok` leave the open groups and appear
under recent finished jobs with their recorded or derived `duration_s`.

## Client and read-only view

[`scripts/event-record.sh`](../scripts/event-record.sh) validates NDJSON
streams and appends validated records through a pluggable sink configured by an
environment variable, spooling locally if the sink fails so callers are never
blocked. [`scripts/event-view.sh`](../scripts/event-view.sh) reads one or more
NDJSON files offline and prints the grouped plain-text job summary without
writing any files. Run either script with `--help` for its flags, sink syntax,
and exit behavior.

## Emitters and opt-in switch

Event emission from kit launchers and gates is off by default. Set
`EVENT_STREAM_EMIT=1` in the environment to emit v1 records through
[`scripts/lib/event-emit.sh`](../scripts/lib/event-emit.sh) to
[`scripts/event-record.sh`](../scripts/event-record.sh); any other value or an
unset variable is a silent no-op, and emission errors never fail or block the
caller.

| Script | Events emitted |
| --- | --- |
| [`scripts/agent-launch.sh`](../scripts/agent-launch.sh) | `job.started` right before starting the adapter |
| [`scripts/commandcode-wrapper.sh`](../scripts/commandcode-wrapper.sh) | `job.started` before the model run, then `job.finished` or `job.stopped` with duration |
| [`scripts/fireworks-flex.sh`](../scripts/fireworks-flex.sh) | `job.started` before the request, then `job.finished` or `job.stopped` with duration and reported token counts |
| [`scripts/post-review-comment.sh`](../scripts/post-review-comment.sh) | `model_check.posted` after a comment is posted |
