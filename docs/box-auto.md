# Route box-auto issues with Gemini Decision 2

Route an issue labeled `box-auto` to one eligible local or box lane and one
implementation strategy without free-form LLM text. The CLI combines a
deterministic hard-constraint gate with one `gemini-decision-2` Decisions API
request.

Related: [`scripts/README.md`](../scripts/README.md),
[`docs/agy-quota-and-coding-lanes.md`](agy-quota-and-coding-lanes.md).

## Run the CLI

[`scripts/box-auto.sh`](../scripts/box-auto.sh) wraps
[`scripts/box_auto.py`](../scripts/box_auto.py), which is also the reusable
library module. Run it from the repository root:

```bash
scripts/box-auto.sh --issue-file issue.json --mock-response response.json
scripts/box-auto.sh --repo OWNER/REPO --issue 123 --lanes-file lanes.json
scripts/box-auto.sh --issue-file issue.json --dry-run
```

`--issue-file` reads a GitHub-style issue JSON object with `title`, `body`,
optional `number`, `labels`, `comments`, `url`, `state`, and optional
`repo_metadata`. `--repo` with `--issue` reads the issue through
`gh issue view` and never writes to GitHub. `--require-label box-auto` fails
closed when the issue does not carry that label.

Live runs need `GEMINI_API_KEY` in the environment. `--dry-run` and
`--mock-response FILE` make no network call and need no key. The API key is
never printed or written to the decision artifact.

## Stage 1: deterministic machine gate

The gate filters every configured lane before any model call. A lane is
ineligible when any of these conditions holds:

- `available` is false, or `--availability LANE=unavailable` was passed.
- `exhausted` is true, or `--availability LANE=exhausted` was passed.
- `quota_remaining` is zero or less, or `--quota LANE=0` was passed.
- `peak_restricted` is true and the current clock falls inside one of its peak
  windows.

`--now` accepts an ISO-8601 timestamp and `--timezone` accepts an IANA name.
The catalog timezone defaults to UTC. A peak-restricted lane without its own
`peak_windows` uses the catalog `peak_windows`, which default to 09:00 to
17:00 every day. Windows support an optional `days` list such as
`["mon", "tue", "wed", "thu", "fri"]`.

`--lanes-file` accepts either a list of lane objects or an object with
`lanes`, `timezone`, and `peak_windows`. Copy
[`templates/box-auto-lanes.example.json`](../templates/box-auto-lanes.example.json)
outside the checkout and edit it. Lane fields:

| Field | Meaning |
| --- | --- |
| `name` | Required unique option id used in the `selected_lane` question |
| `strength` | Non-negative integer; higher is stronger, ties keep file order |
| `description` | Criteria text for the lane choice question |
| `peak_restricted` | Exclude the lane during its peak windows |
| `peak_windows` | Optional list of `{start, end, days}` windows for this lane |
| `available` | Set false to remove the lane from eligibility |
| `exhausted` | Set true when the lane quota is spent |
| `quota_remaining` | Optional number; zero or less marks the lane exhausted |

Without `--lanes-file`, the built-in lanes are `opencode` (strength 30),
`goat` (20), and `fireworks` (10), all unrestricted.

Hard rules:

- A forced lane from `--force-lane` must still pass every hard constraint.
  Forcing a peak-restricted or exhausted lane fails closed.
- If exactly one lane is eligible, or `--force-lane` selects an eligible lane,
  the gate records `chooser: "machine-gate"` and omits the `selected_lane`
  question from the API request.
- If no lane is eligible, the CLI exits non-zero and never fabricates a lane.

## Stage 2: one Gemini Decision 2 request

The CLI sends one POST to
`https://generativelanguage.googleapis.com/v1beta/decisions` with
`model: "gemini-decision-2"`, the issue title, body, comments, labels, and
optional repository metadata as shared input, and these typed questions:

| Question | Type | Options or rubric |
| --- | --- | --- |
| `implementation_strategy` | `choice` | `direct_edit`, `plan_then_build`, `needs_clarification` |
| `selected_lane` | `choice` | The Stage 1 eligible lane names, omitted when the gate settled the lane |
| `high_risk_change` | `noul` | Locks, concurrency, control flow, auth or secrets, CI workflows |
| `material_ambiguity` | `noul` | Missing or contradictory requirements or acceptance criteria |
| `complexity` | `score` | Five ordered rubric levels from 1 to 5 |

The Decisions API returns an expected rubric index from 0 to 4. The artifact
reports `complexity` as `1 + score` in the 1 to 5 range and
`complexity_level` as the rounded 1 to 5 level. The response parser requires
typed answers, valid option ids, probabilities in `[0, 1]`, confidence in
`[0, 1]`, and valid usage counts. Malformed or partial responses fail closed.
The optional `legend` on a `score` answer is accepted both as a list of level
labels and as the live API's object mapping the 0-based level index to its
label, and is preserved as received; any other `legend` shape fails with the
field name and the received JSON type, and no error prints the API key.

## Fallback rules

The confidence threshold defaults to `0.70` and is configurable with
`--threshold` from 0 to 1. A `noul` answer counts as true when its probability
is at least 0.5 or when its confidence is below the threshold, so low
confidence fails on the conservative side. A `choice` or `score` answer below
the threshold triggers the matching fallback.

Rules apply in this order:

1. `material_ambiguity` true sets `implementation_strategy` to
   `needs_clarification`.
2. A model choice of `needs_clarification` is preserved.
3. `high_risk_change` true, low confidence on `implementation_strategy`, or low
   confidence on `complexity` sets `implementation_strategy` to
   `plan_then_build`.
4. When the gate settled the lane, `chosen_lane` stays on the gate lane and
   `chooser` stays `machine-gate`. Otherwise `chooser` is `decision-model`, and
   `high_risk_change` true or low confidence on `selected_lane` replaces the
   model lane with the strongest eligible lane.

The artifact records `fallback_reason` and a `fallback` object with
`triggered`, `reason`, `reasons`, `actions`, `lane_action`, and
`strategy_action`. Confident, safe answers keep the model choices.

## Output, dry run, and safety

The default stdout format is JSON. `--format markdown` prints the concise run
log summary, and `--format both` prints JSON followed by Markdown.
`--json-out PATH` and `--markdown-out PATH` write the same outputs to files.
The JSON artifact includes `chooser`, `chosen_lane`,
`implementation_strategy`, `high_risk_change`, `material_ambiguity`,
`complexity`, calibrated `probabilities` and `confidence`, `gate` candidates
with exclusion reasons, `model_answers`, `api` usage, `fallback`, and
`summary_markdown`.

`--dry-run` without a mock response prints the gate result and planned request
with `decision_complete: false` and no chosen lane unless the machine gate
settled it. `--mock-response FILE` evaluates a recorded Decisions API response
offline and produces the full decision artifact. `--dry-run` combined with
`--mock-response` marks the artifact as a dry run and mock.

Fail-closed behavior:

- Missing `GEMINI_API_KEY` on a live run, invalid issue or lane JSON, an
  unknown or ineligible forced lane, or no eligible lane exits non-zero.
- HTTP errors, network failures, invalid JSON, and malformed answers exit
  non-zero with a clear error and no decision artifact.
- The script reads GitHub only with `gh issue view`. It never edits labels,
  comments, approves, merges, or closes issues or pull requests, and never
  modifies `.github/workflows/`.
- The only file writes are the optional `--json-out` and `--markdown-out`
  paths.

Exit status: 0 when a decision or dry run is printed, 1 on an API, fetch, or
parse error, and 2 on bad input, configuration, or no eligible lane.

## Tests

Unit tests use mocked HTTP transports and recorded responses only. They make no
live API or GitHub calls:

```bash
python3 -m unittest scripts/tests/test_box_auto.py
```
