# Workstation wrapper scripts for headless `agy` handoffs

Use [`agy-docs-launch.sh`](agy-docs-launch.sh) and
[`agy-docs-collect.sh`](agy-docs-collect.sh) to collapse a workstation
documentation handoff into one `Shell` call for launch and one `Shell` call for
collection. Batching by phase reduces Grok local-execution approval cards
without widening Auto-review Allow lists or Antigravity permissions.

See [`../docs/workstation-handoffs.md`](../docs/workstation-handoffs.md) for the
full workstation handoff rules.

## Choose agents and models from config

Agent and model names live in `~/.config/agent-ops-kit/agents.json` (override
with `AGENT_OPS_KIT_CONFIG`), not in shared scripts. Copy
[`../templates/agent-config.example.json`](../templates/agent-config.example.json)
and edit it. Each entry names an adapter under `scripts/agents/`, a display
name, a provider, and whether a bot may launch it.

Launches fail closed: a missing or invalid config, an unknown lane or agent, an
unprovisioned entry, a missing adapter, or an entry mode the adapter does not
list in `scripts/agents/<adapter>/modes` exits 2 before anything starts. The
modes file exists so a lane cannot point at an adapter that would only reject
the launch later; `--validate` checks it for every installed adapter.
`who_can_launch` replaces a blanket rule per agent, so a maintainer-only seat
stays unavailable to bots while a bot-allowed seat can serve both callers. The
`issue` entry mode exists so a maintainer-only seat can still take coding work:
the bot only prepares the agent-task Issue and the maintainer runs the agent
remotely from it, so nothing a bot runs can start that seat. A `null` model
id marks an id nobody has confirmed yet, so a guessed id never reaches a
launch. The null-id launch rule is data in
[`../policy/rules`](../policy/rules). Run `scripts/agent-launch.sh --help`
for flags, the hand-off and null-id rules, and the lane and agent names in
the loaded config.

The Command Code (Pro plan) adapter (`scripts/agents/goat/`) runs read-only
`patch` and `review` modes and a gated `write` mode; see
[`../docs/goat-adapter.md`](../docs/goat-adapter.md). The adapter runs on the
box with an API key from the environment (its default). For a run that uses a
workstation login instead, the launcher
[`scripts/commandcode-wrapper.sh`](commandcode-wrapper.sh) checks the login
and starts the adapter with it; see `scripts/commandcode-wrapper.sh --help`.
A free model that the config lists runs only on a repository confirmed public.

## Start agy from a maintainer-applied label

[`agy-label-launch.sh`](agy-label-launch.sh) polls one repository and runs agy
on at most one Issue per launch, only when an allowed actor added the label
after review, and stops at a draft pull request. See
[`../docs/agy-label-launcher.md`](../docs/agy-label-launcher.md).

## Run launch and collection in two workstation shell calls

Write long briefs on the Grok box and `CopyFromBox` them into `$HOME/agy-inbox/`
instead of a large Mac heredoc (see
[Prepare agy docs briefs without long Mac heredocs](../docs/launch-approvals-and-collection.md#prepare-agy-docs-briefs-without-long-mac-heredocs)).
Call one workstation `Shell` per phase after the brief exists under
`$HOME/agy-inbox/`:

1. **Launch (`agy-docs-launch.sh`)**: validates that `<repo>` is a plain
   basename, verifies that `$HOME/agy-work/<repo>` exists and resolves inside
   `$HOME/agy-work`, verifies that `<brief-path>` resolves inside
   `$HOME/agy-inbox/`, resolves the model (default `gemini-4-carbon-medium`;
   overridden by the optional 4th argument, `AGY_DOCS_MODEL`, or `AGY_MODEL`),
   generates per-run settings (see
   [Docs launches generate per-run settings](#docs-launches-generate-per-run-settings)),
   starts `agy --project "$HOME/agy-work/<repo>" --model "$model" --settings
   <settings> -p`, writes `$HOME/agy-inbox/<stem>.pid`, `<stem>-stdout.log`,
   and `<stem>-stderr.log`, and waits for the run to finish (see
   [Shared launch retry](#shared-launch-retry)). Operators who need a
   detached session can run the launcher itself under a terminal multiplexer
   or `nohup`.

   ```bash
   scripts/agy-docs-launch.sh <repo> ~/agy-inbox/<brief>.txt [log-stem] [model]
   ```

   The script defaults to Gemini 4 Carbon (`gemini-4-carbon-medium`), the same
   default as the review launcher. Override the
   model via the 4th argument, the `AGY_DOCS_MODEL` environment variable, or
   `AGY_MODEL` (resolved in that order).

2. **Collect (`agy-docs-collect.sh`)**: inspects the recorded PID file (or falls
   back to process lookup), prints `git status -sb`, current branch, the last
   three commits, up to five open pull requests via `gh pr list`, and the last
   80 lines of the stdout and stderr logs.

   ```bash
   scripts/agy-docs-collect.sh <repo> [log-stem]
   ```

## Review launches generate per-run settings

[`agy-review-launch.sh`](agy-review-launch.sh) prepares a model-review run
folder and writes its `settings.json` on every launch from
[`templates/agy-review-settings.json`](templates/agy-review-settings.json). The
template has one variable, `@RUN_DIR@`, and the launcher replaces it with the
resolved physical run folder path, so a copied settings file cannot point at an
older run.

```bash
scripts/agy-review-launch.sh <run-name> <repo-checkout> <brief-path> [model]
```

Flow:

1. `<run-name>` must be a plain token (`[A-Za-z0-9._-]+`, not `.` or `..`, no
   leading `-`). The run folder is `$HOME/agy-work/runs/<run-name>`; the
   launcher refuses a symlinked folder or one that resolves outside that root.
2. `<repo-checkout>` must exist and resolve inside `$HOME/agy-work`.
   `<brief-path>` must be readable; when it is not already `<run>/BRIEF.md`,
   the launcher copies it there.
3. The launcher regenerates `<run>/settings.json` from the template and
   overwrites any existing file. It never reads settings from another run
   folder.
4. [`lib/agy-settings-check.sh`](lib/agy-settings-check.sh) parses
   `.permissions.allow[]` and fails when an entry is empty, is not a strict
   `name(argument)` entry with one parenthesis-free argument, or resolves
   outside the run folder, including escapes through `..` or a symlink. Every
   non-`command` argument is treated as a path; wildcards, an empty allow list,
   a non-string entry, invalid JSON, or a symlinked settings file also fail.
5. After the check passes, a launch refuses a symlinked `settings.json`,
   `BRIEF.md`, generated settings temp file, `agy.log`, `agy.stderr.log`, or
   `agy.pid`. It then starts `agy` with cwd set to the run folder and writes
   those three files. Idle-sleep wrapping and the single automatic relaunch
   are provided by the shared helper (see
   [Shared launch retry](#shared-launch-retry)).

Use `--dry-run` to create the run folder and settings, run the check, and print
the command (including `caffeinate -i` when the wrapper would be used) without
starting `agy`. Use `--check-settings <settings.json> <run-dir>` to run only
the check on an existing file. Neither flag waits or retries, and neither has
side effects beyond the folder and settings already created for the dry run.

The launch keeps the existing guarantees: no
`--dangerously-skip-permissions`, no edits to global Antigravity settings, and
`--settings` stays session-only. The model defaults to `gemini-4-carbon-medium`;
the fourth argument or `AGY_REVIEW_MODEL` overrides it.

## Docs launches generate per-run settings

[`agy-docs-launch.sh`](agy-docs-launch.sh) uses the same generation and check
as the review launcher, from [`lib/agy-settings-check.sh`](lib/agy-settings-check.sh).
The write root is the resolved checkout `$HOME/agy-work/<repo>`:

1. On every launch it writes `$HOME/agy-inbox/<stem>.settings.json` from
   [`templates/agy-docs-settings.json`](templates/agy-docs-settings.json),
   replacing `@RUN_DIR@` with the checkout path. It overwrites any existing
   file, never reads settings from another run, and never writes into the
   checkout, so `git status` stays clean.
2. The check from step 4 above runs with the checkout as the run folder. An
   entry that points at another checkout, or escapes through `..` or a
   symlink, fails before launch with a message that names the entry and its
   resolved path.
3. The launcher refuses a symlinked checkout, settings file, settings temp
   file, PID file, or log file, and a checkout path that holds a quote,
   backslash, parenthesis, wildcard, or control character. It then passes the
   file as `--settings`, which stays session-only. Idle-sleep wrapping and
   the single automatic relaunch are provided by the shared helper (see
   [Shared launch retry](#shared-launch-retry)). The launcher now waits for
   the worker; that is a contract change from the earlier fire-and-forget
   `nohup` start.

The template allows `write_file` on the checkout plus the same read-only
commands as the review template. It narrows what a docs worker may do and never
widens an allow list; run `git` and `gh` steps outside the worker. The usage
signature and printed lines stay the same, plus a new `SETTINGS=` line.

## Shared launch retry

[`agy-review-launch.sh`](agy-review-launch.sh) and
[`agy-docs-launch.sh`](agy-docs-launch.sh) delegate to the agy adapter, which
sources [`lib/launch-run.sh`](lib/launch-run.sh). The former
[`lib/agy-launch-run.sh`](lib/agy-launch-run.sh) remains as a deprecated shim
for one cycle. The helper owns idle-sleep wrapping and the single automatic
relaunch budget; that logic must not live in an adapter.

- On macOS (`uname -s` is `Darwin`), when `caffeinate` is on `PATH`, the
  helper holds an idle-sleep assertion with `caffeinate -i` for the lifetime
  of `agy` (Apple `caffeinate(8)`). On Linux, or when `caffeinate` is
  missing, `agy` starts unwrapped; a missing binary is not an error.
- The helper waits for the run. It retries **exactly once, in total**, when
  stdout is empty (0 bytes or missing), when stderr contains the official
  headless auto-deny notice (`headless mode cannot prompt for`), or when
  both stdout and stderr stop growing for `AGY_LAUNCH_STALL_SECONDS`
  (default 900 seconds; set to `0` to disable) while the child PID is still
  alive (`kill -0` only; the helper never inspects process arguments). The
  stall fallback is conservative: official headless mode auto-denies tools
  that need approval and exits rather than hanging on a prompt. A second
  empty, auto-deny, or stall result exits 1 (fail closed) and asks the
  operator to inspect the logs. Do not add allow-rules or pass
  `--dangerously-skip-permissions`.
- An auto-deny or stall retry appends this instruction to a new brief file
  and leaves the original brief unchanged: "use simple commands one at a
  time; no pipes, no redirects, no regex special characters." A generic
  empty-output retry does not append that instruction.
- Empty stdout is still 0 bytes or missing. Whitespace-only counts as
  non-empty. A non-empty review log without a `VERDICT` line is a review
  quality issue, not a launch failure, and does not retry.
- **A relaunch consumes model quota again.** Treat the automatic retry as a
  second paid/quota run, not a free restart.
- The helper never edits that run's `settings.json`, never widens an allow
  list, never touches global Antigravity/agy settings, and never reads or
  writes secrets.

## Safety boundaries remain unchanged

Keep every existing launch confirmation and permission boundary in place when
using the wrapper scripts:

- **Choice cards still gate heavy launches**: the operator confirms on the chat
  choice card or widget before Grok Bot invokes `agy-docs-launch.sh`.
- **No permission escalation**: no launcher passes
  `--dangerously-skip-permissions`, edits the global Antigravity
  `settings.json`, or widens Grok Auto-review Allow rules. The per-run settings
  only narrow the session.
- **Headless soft-deny still stops the worker**: if the `agy -p` worker hits a
  `soft-deny`, `unknown_command`, or `unsupported_tool` error, it stops and
  reports the exact command and reason so the operator can review permissions
  offline.
- **One `argv`-style command per worker tool call**: inside the `agy` session,
  the worker must still issue one simple command per `RunCommand` tool call for
  any allow-listed verification command. The worker does not run `git` or `gh`;
  commit, push, and the draft pull request happen in the collect step.

## Local gate checks

The `agent-git`, `model-ids`, and `model-check-required` checks, the
`agent-launch.sh` lane rules, and the `post-review-comment.sh` pre-post
rules hold their allow and deny lists, line cap, command patterns, owners,
byte cap, model-line, body-scan, draft/open, and record rules in
[`../policy/rules`](../policy/rules); one evaluator applies one rule
order, so the checks cannot drift apart. Run
`scripts/policy-eval.sh --help` for the flags.

[`dev-loop-gate.sh`](dev-loop-gate.sh) prints the G1 to G7 table and runs the
`line-cap` and `docs-sweep` checks. The table also runs an `npm-ci` preflight
that fails when `package-lock.json` sits beside a missing `node_modules`;
`--check npm-ci` runs that rule alone. A `node-pin` preflight fails when the
local Node major or a workflow departs from the `.nvmrc` or `engines.node`
pin; `--check node-pin` runs that rule alone. The script also runs a `pr-state`
check that reads one pull request through `gh`, and a `deploy-hash` check that
waits for a deployed asset to change. `pr-state`, `review-ready`, and
`deploy-hash` are the networked paths. The `review-ready` and
`review-citations` gates guard the model review loop. Why they exist is in
[`../templates/dev-loop/REVIEW-GATES.md`](../templates/dev-loop/REVIEW-GATES.md);
flags, rows, and exit codes are in `scripts/dev-loop-gate.sh --check
review-ready --help` and `--check review-citations --help`. See
[`../templates/dev-loop/GATES.md`](../templates/dev-loop/GATES.md#named-checks).

[`dependabot-red-prs.sh`](dependabot-red-prs.sh) is the read-only weekly
hygiene check for open Dependabot pull requests. It flags a pull request whose
checks are red or that has stayed open longer than `--days` (default 3), and it
never comments, closes, rebases, or merges. See
[`../docs/security-audit-lanes.md`](../docs/security-audit-lanes.md#flag-red-dependabot-pull-requests-weekly).

[`work-graph.sh`](work-graph.sh) prints two read-only views of stuck work; run
`scripts/work-graph.sh --help` for its output and options.

[`event-record.sh`](event-record.sh) validates and appends v1 NDJSON event
records to a pluggable sink, and [`event-view.sh`](event-view.sh) prints a
read-only plain-text summary of open and finished jobs (see
[`../docs/event-stream.md`](../docs/event-stream.md) and `--help` on each
script).

[`lane-tally.sh`](lane-tally.sh) compares the lane each merged pull request's
Issue recommended with the lane that did the work and prints one row per pull
request plus a summary (see [`../docs/lane-tally.md`](../docs/lane-tally.md)
and `--help`).

[`post-review-comment.sh`](post-review-comment.sh) is the mechanical
pre-post gate for a model-review comment: it posts one issue comment only
when every check passes, and it never approves, merges, labels, or edits.
The checks live in [`../policy/rules`](../policy/rules). Run
`scripts/post-review-comment.sh --help` for flags and exit codes.
[`review-scope.sh`](review-scope.sh) adds a deterministic pre-post scope
filter so findings that cite only unchanged paths are dropped or refused
before posting; run `scripts/review-scope.sh --help` for its policy and
flags.

[`gemini-batch.sh`](gemini-batch.sh) runs Gemini API Batch jobs on the box for
public allowlisted repositories only (rules in [`../policy/rules`](../policy/rules))
and shares the monthly budget via `reserve`/`settle`/`release`/`import`; see `--help`.
A consumer evaluation run reserves with `--job eval` (Argon, shared caps, not counted as `check`).

The consumer's scheduler (a GitHub Actions schedule or a box timer) runs
`scripts/gemini-batch.sh slot --slot <name>` twice a day. Because a Gemini
batch is bound to one model, each slot run submits at most one batch per model:
one Argon batch for all pending model checks, and one Flash batch for every
summary-type job due in that slot (daily jobs pinned to that slot, matching
weekly jobs, and matching monthly jobs). Two consumer config files drive `slot`:
`GEMINI_BATCH_SLOTS_FILE` (copied from
[`../templates/gemini-batch-slots.example.json`](../templates/gemini-batch-slots.example.json))
defines the timezone offset, latency window, slots, jobs, and an `excluded` list
for private personal inputs that are never sent to a provider;
`GEMINI_BATCH_DENY_FILE` (copied from
[`../templates/gemini-batch-deny.example`](../templates/gemini-batch-deny.example))
holds POSIX ERE deny patterns checked per request alongside the secret scan.
Use `plan` to validate the slot config without network calls or state locks.
Finished slot jobs write per-date files plus `relay/<job>.md` and
`relay/<job>.json` (`Status: fresh` or `Status: stale` with `Expected-date`
and `Result-date` once a deadline passes, refreshed by `slot` or `relay`) so a
chat agent only forwards results. Per-day records under `daily/<YYYY-MM-DD>.json`
(printed by `day`) track requests, tokens, cost, refusals, and skips. The
workflow `.github/workflows/gemini-batch.yml` only tests the script with a fake
`gh` and a fake `curl` on Linux and macOS bash 3.2; it never calls the provider.

The monthly caps are the consumer's own values; kit ships none. Copy
[`../templates/gemini-batch-budget.example`](../templates/gemini-batch-budget.example)
out of the checkout, set the six caps (`month_batches`, `month_requests`,
`month_check_requests`, `month_in_tokens`, `month_out_tokens`,
`month_cost_microusd`), and point `GEMINI_BATCH_BUDGET_FILE` at your copy. A
missing, unreadable, incomplete, duplicated, unknown or non-numeric entry
refuses every reservation, so there is no default cap and no unlimited run.
Reservations are upper bounds: each request is priced at its full output cap, so
size the count and token caps so that the cost cap is the one you expect to hit
first. The fixed per-request limits stay in [`../policy/rules`](../policy/rules).
Keep your copy in your own private config, not in a public repository.

[`fireworks-flex.sh`](fireworks-flex.sh) is the Fireworks launcher: one
chat-completions call with thinking off (`reasoning_effort` `none`), a
secret-pattern scan of the input and the answer, and a non-zero exit with no
output file when the answer is empty or `finish_reason` is `length`. It needs
`FIREWORKS_API_KEY`; see `--help`. Where it sits in a lane order, and any
spend ceiling, are the consumer's own config; see
[`../docs/agy-quota-and-coding-lanes.md`](../docs/agy-quota-and-coding-lanes.md#fireworks-flex-launcher).

A consumer can opt one of its own private repositories in to model checks. Kit
names no private repository: the consumer lists `OWNER/REPO` in the
`GEMINI_BATCH_PRIVATE_REPOS` environment variable (space or comma separated) or
in the file named by `GEMINI_BATCH_PRIVATE_REPOS_FILE`. Only that exact name
gets the private-visibility refusal relaxed. Fork, draft, author, cap, model,
and secret-pattern rules still apply. **Risk:** for an opted-in repository the
pull request diff, which is private code, is sent to the Gemini API. Before it
is sent, `gitleaks` must run on the diff and pass; a finding, a missing
`gitleaks`, or a `gitleaks` error submits nothing. Weekly jobs never read an
opted-in repository.

## Report worktrees that are safe to clean up

[`worktree-cleanup-report.sh`](worktree-cleanup-report.sh) reports git
worktrees whose pull request is merged or closed, the size of their Rust
`target` directory, and the commands the maintainer can paste to reclaim the
disk: a `cargo clean` run inside the worktree and a `git worktree remove` run
from the parent clone. The script is print-only by design. It never deletes,
prunes, cleans, or resets anything, it has no flag that deletes, and it only
reads: `git status`, `git rev-parse`, `git worktree list`, `git remote get-url`,
`du`, and `gh pr list`. Its tests snapshot the whole fixture tree before and
after every mode and assert it is byte-identical.

```bash
scripts/worktree-cleanup-report.sh --worktree "$worktree_dir"
scripts/worktree-cleanup-report.sh --root "$lanes_root"
```

A worktree is ready for cleanup only when its branch has no open pull request,
its newest merged or closed pull request recorded exactly the current HEAD as
its head (so nothing is unpushed and the branch name was not reused), and its
tree has no uncommitted or untracked change. Only github.com origins are read;
pass `--repo` for any other remote. Anything else is listed as not ready with
the reason (open or draft pull request, no pull request, dirty tree, head
differs from pull request, detached head, main working tree, or a gh problem)
and prints no commands.

A lane launcher or collector can call the single-worktree mode when a run
ends. The call stays exit 0 even when gh is missing or a `gh` call fails; the
row then shows the reason instead, so an end-of-run report never fails the
collection. Run `scripts/worktree-cleanup-report.sh --help` for both modes,
the tsv fields, and the exit codes.

## Prepare a coding-agent task issue

Use [`agent-task-issue.sh`](agent-task-issue.sh) when a bot must write a
coding, review, or docs task as a GitHub Issue before any coding agent
works on it. The issue is the single task spec. For `agy`, the maintainer
hands the issue over; a bot launches `agy` only through `scripts/agent-launch.sh`
for a seat configured `who_can_launch: bot`.

```bash
scripts/agent-task-issue.sh --agent opencode --repo OWNER/REPO \
  --title "..." --file path/to/filled.md
```

Copy [`../templates/agent-task-issue.md`](../templates/agent-task-issue.md),
fill every placeholder, and pass the filled copy with `--file`, or pass the
section flags instead. `--agent` is required and must be one of the allowed
agent names. `--dry-run` prints the rendered body and calls no `gh` command.
The target repository comes from `--repo`, `AGENT_TASK_REPO`, or the local
`agent-ops-kit/agent-task-repo` config file. Creating a missing `agent-task` or
`agent:<name>` label requires `--create-label`; without that flag the script
fails and creates nothing.

## Route box-auto issues

[`box-auto.sh`](box-auto.sh) wraps [`box_auto.py`](box_auto.py), a CLI and
reusable module that filters box lanes with a deterministic peak, availability,
and quota gate, then asks `gemini-decision-2` one typed Decisions API request
for the implementation strategy, eligible lane, risk, ambiguity, and
complexity. It emits a JSON decision artifact and Markdown summary, fails
closed on missing `GEMINI_API_KEY`, invalid input, or API errors, and reads
GitHub only with `gh issue view`. `--dry-run` and `--mock-response` make no
network call. Tests mock every HTTP response.

```bash
scripts/box-auto.sh --issue-file issue.json --mock-response response.json
scripts/box-auto.sh --repo OWNER/REPO --issue 123 --lanes-file lanes.json
```

See [`../docs/box-auto.md`](../docs/box-auto.md) for the lane schema, fallback
rules, and output fields.

## Check rate limiting on one URL

[`rate-limit-check.sh`](rate-limit-check.sh) sends a sequential burst to one URL
and reports whether the limit is enforced. Use `--mode enforce` to require a
429 with a `Retry-After` inside the window, or `--mode detect` to fail when
every response succeeds on a route that should be limited. The script sends no
credentials, cookies, or custom auth headers, and it never follows redirects.
A live URL run stays a manual step; tests use a local fixture server.

```bash
scripts/rate-limit-check.sh --base-url https://example.com \
  --path /health --limit 100 --window 60 --mode detect
```

Run `scripts/rate-limit-check.sh --help` for flags and exit codes. The Durable
Object limiter it verifies lives in
[`../templates/workers-do-rate-limiter/`](../templates/workers-do-rate-limiter/README.md).

## Deploy a Worker through one shared script

[`worker-deploy.sh`](worker-deploy.sh) runs the preflight and the deploy for one
Worker, so a maintainer machine and the reusable workflow execute the same
steps. The preflight runs `npm ci`, a typecheck, the package tests, and
`npx --no-install wrangler deploy --dry-run`. Deploy mode repeats the preflight,
then runs `npx --no-install wrangler deploy`, prints `version_id=<id>` on stdout,
and appends the same line to `GITHUB_OUTPUT` when that file is set.

```bash
scripts/worker-deploy.sh --dir <worker-dir> --mode preflight
scripts/worker-deploy.sh --dir <worker-dir> --mode deploy
```

The optional post-deploy smoke and rate-limit hook stay off by default. The
script refuses shell xtrace and redacts token, secret, password, and key values
from all child output. Run `scripts/worker-deploy.sh --help` for the flag list
and exit behavior. See
[`../docs/worker-deploy.md`](../docs/worker-deploy.md) for the reusable workflow,
token wiring, concurrency, and rollback.
