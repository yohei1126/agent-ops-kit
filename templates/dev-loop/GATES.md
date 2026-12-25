# Gate decision table G1 to G7

Use this table to decide, before and during one implementation job, whether the
development loop may continue. Each gate has a local input, a PASS condition,
and the action to take when PASS does not hold.

The table is for a coding agent and an operator. It needs no network and no
secrets. Ambiguous judgments use [`RUBRIC.md`](RUBRIC.md). The human pass is
[`CHECKLIST.md`](CHECKLIST.md).

## How to read a row

- **Input** is the local fact the gate needs.
- **PASS** is the only state that lets the loop continue unchanged.
- **Other** is the routing state when PASS does not hold. Some gates route to a
  judgment instead of a hard stop.
- **Action** is what the agent or operator does next.

## Machine table

| Gate | Name | Input | PASS | Other | Action |
| --- | --- | --- | --- | --- | --- |
| G1 | Checkout and worktree lock | Expected branch, required paths under `~/agy-work/<alias>`, count of open jobs and PRs | Branch and paths match, and the worktree/checkout lock holds: 1 PR / 1 Issue at a time for this job | Any mismatch, or a second active job | Do not start. Send a one-line FYI. Fix the checkout or close the other job first. |
| G2 | Soft-deny | Consecutive empty soft-deny count; current model lane | Count is under 2, or the run already switched to OpenCode | Empty soft-deny occurred twice in a row | Stop. Switch to OpenCode Flash. Never widen Allow. Report the exact command and reason. |
| G3 | Lock and matching constraint | Diff kind | Diff is only a lockfile plus the matching constraint file, so Argon SKIP applies as light review | Anything else: route to Argon-need judgment with tier A of the rubric. This is not an Argon skip. | Lock only: record the light-review skip. Else: label Argon need with tier A before review. |
| G4 | Draft | PR state and whether the operator explicitly said ready | PR is a draft, or it is ready and the operator explicitly said ready | Ready without an explicit operator instruction | Create or convert the pull request to draft. |
| G5 | Vulnerability silence | OSV, Dependabot, or other vulnerability findings | No finding is silently ignored | A finding is dropped without a recorded decision | Block and report the finding with its source. |
| G6 | RETRO ingest | `pr-merged` event plus an Issue comment whose first line is `## RETRO` | Marker present, so the ingest path may run | Marker absent | Stay quiet: v1 silence, no invented retro. Wait for a later marker. |
| G7 | One job | Count of implementation jobs and pull requests in this loop | 1 implementation job equals 1 PR | A second job or a second PR is requested | Refuse the new job, or send a completion report only. |

## Gate notes

### G1: checkout and worktree lock

G1 is the hard preflight. A failure means do not start. The worktree lock is a
job rule, not a git feature: one pull request and one Issue stay active for this
job, and a second job waits until the first closes.

### G2: soft-deny

A soft-deny is a permission refusal, `unknown_command`, or `unsupported_tool`
result. Stop and report the exact command and reason. An empty reply twice in a
row is the same signal. Use OpenCode Flash at that point. Do not widen Allow to
get past the refusal.

### G3: lock and matching constraint

G3 has a fixed orientation:

- Diff is only a lockfile plus the matching constraint file: Argon SKIP, light
  review.
- Any other diff: go to Argon-need judgment with tier A of the rubric, not
  Argon skip.

Do not describe the second branch as "Argon gate out" or "Argon skip". A
non-pass in G3 is a judgment about the first review, not permission to remove
the review. Keep re-review separate under item 2 of the rubric.

### G4: draft

Draft is the default. A ready pull request needs an explicit operator
instruction in the current job, not an inference from a merged earlier job.

### G5: vulnerability silence

Every OSV, Dependabot, or other vulnerability finding gets a recorded decision:
fix, accepted risk, or not applicable. Silence is not a decision.

### G6: RETRO ingest

G6 only opens the ingest path when the marker is present. Absent marker is not a
failure to repair. v1 stays quiet and does not invent a retro, a rule line, or a
memory write.

### G7: one job

One implementation job produces one pull request. A new request during an open
job gets a refusal or a completion report, not a second branch of work.

## Floors

These floors hold across every gate:

- Empty soft-deny twice: switch to OpenCode.
- No Allow widening mid-run.
- Draft pull request by default.
- No vulnerability silence.
- `## RETRO` absent: stay quiet.
- 1 job equals 1 PR.

## Named checks

[`../../scripts/dev-loop-gate.sh`](../../scripts/dev-loop-gate.sh) prints the
G1 to G7 table by default. It can also run one named check, so a single local
rule can gate a pull request without the full table.

```bash
scripts/dev-loop-gate.sh --check <id> [--strict] [--repo <root>] [--config <path>]
```

- `--check <id>` runs only that check and skips the G1 to G7 table. The
  implemented ids are `agent-git`, `line-cap`, `npm-ci`, `node-pin`,
  `license-allowlist`, `docs-sweep`, `docs-usage-dup`, `exit-code-selfcmp`,
  `prose-dashes`, `md-links`, `model-ids`,
  `model-check-required`, `model-check-fresh`, `pr-state`, `review-ready`,
  `review-citations`, `deploy-hash`, `loop-intake`, `checkable-pr`, `child-env`,
  `instruction-hygiene`, `fresh-receipt`, and `prompt-no-repo-cmds`. Why the review gates
  exist is in [`REVIEW-GATES.md`](REVIEW-GATES.md); flags and exit codes are in
  `--help`. Other ids, including `all`, exit 2 as unimplemented.
- `--strict` turns advisory FAIL rows into a non-zero exit. Without it the
  rows stay advisory. Run `scripts/dev-loop-gate.sh --help` for the exception
  checks and the full result-to-exit mapping.
- `--repo <root>` points the check at any git work tree. The default is the
  work tree of the current directory. All git calls run with `git -C`. A path
  that is not a git work tree is a usage error; see `--help`.
- `--config <path>` reads a gate config. The default is
  [`gate.config.json`](gate.config.json) next to this file, resolved from the
  script location, so `--repo` can point at another checkout. A missing default
  config means a 500-line cap and no docs-sweep exceptions.

The default table needs neither a git work tree nor an installed `git`: outside
one it prints the usual G1 to G7 rows and reports the branch as `unknown`. Only
a named check requires both.

### Exit behavior

Run `scripts/dev-loop-gate.sh --help` for flags, hard-fail checks, and exits.

### line-cap

`--check line-cap` lists tracked Markdown files with
`git ls-files -z -- '*.md'` and counts newlines the way `wc -l` does. Each file
is compared with its cap: the first matching exception cap, otherwise
`line_cap.default`. Untracked files are ignored.

The check prints one FAIL row per over-cap file, then one summary row. With
`--strict`, any over-cap file exits 1.

### npm-ci

`--check npm-ci` stops a job when an npm work tree has a lockfile but no
installed dependencies. It needs a git work tree, the same as the other named
checks: `--repo` selects the work tree, and the default is the work tree of the
current directory.

- `package-lock.json` is a regular file and `node_modules` is not a directory:
  FAIL, and the row tells the operator to run `npm ci`.
- `package-lock.json` is a regular file and `node_modules` is a directory:
  PASS. An empty `node_modules` still passes; the check does not read its
  contents.
- No `package-lock.json` at the root: SKIP. `yarn.lock`, `pnpm-lock.yaml`, and
  nested lockfiles are out of scope.

A `node_modules` path that is a regular file counts as missing. FAIL exits 1
even without `--strict`, the same hard-preflight spirit as G1. The default G1
to G7 table runs this rule as an `NM` row on every run, with a root that falls
back to the current directory when git cannot resolve a work tree. A FAIL there
also exits 1 without `--strict`. The other named checks do not run it, so
`agent-git`, `line-cap`, `docs-sweep`, `prose-dashes`, `md-links`, `model-ids`,
`pr-state`, `deploy-hash`, `review-ready`, and `review-citations` keep their
own exit rules.

### node-pin

`--check node-pin` stops a job when the local Node major differs from the
repository pin, or when a workflow hard-codes a Node version instead of reading
the pin. The same tests can pass on a newer local major and fail in CI, so both
sides have to read one pinned value.

The pin comes from the first source that exists:

1. `.nvmrc` at the repository root. The first non-blank, non-comment line is
   the pin, with whitespace and any trailing comment removed.
2. `package.json` `engines.node`, read with `jq`. If `jq` is missing and only
   `package.json` could pin, the check SKIPs and the row asks for `jq`.

A pin names one major. `.nvmrc` accepts `22`, `v22`, `22.11.0`, and
`v22.11.0`. `engines.node` also accepts `22.x`, `^22`, `~22`, and `=22`.
Anything else, such as `lts/*`, `node`, `>=20`, or `20 || 22`, is a range or an
alias: SKIP, with the value and the reason in the row.

- No pin file: SKIP. A repository that does not run Node in CI is not
  affected.
- A workflow under `.github/workflows/` with an `actions/setup-node` step that
  sets `node-version:` instead of `node-version-file:`: FAIL, and the row names
  the workflow file. Any action ref, such as `@v4` or a commit SHA, is
  inspected.
- `node` missing from `PATH`: FAIL, with a hint to install the pinned major.
- The local major differs from the pin: FAIL, with a hint such as
  `run tests with npx -y node@22 or nvm use`.
- The majors match: PASS.

The workflow rule runs before the local major check, so a hard-coded workflow
fails even when the local Node matches. FAIL exits 1 even without `--strict`,
the same hard-preflight spirit as G1 and npm-ci. The default G1 to G7 table
runs this rule as an `NP` row after `NM`, with the same root fallback, and a
FAIL there also exits 1. The other named checks do not run it.

### docs-sweep

`--check docs-sweep` scans every tracked Markdown file with
`git ls-files -z -- '*.md'` and prints one FAIL row per hit. Untracked files are
ignored. Three rules run:

- `phase`: a phase label with a number, matched case-insensitively by
  `phase[ -]?[0-9]`. `phase-out` and `phases` do not match.
- `link`: a GitHub issue or pull link, either
  `github.com/<owner>/<repo>/(issues|pull)/` or a bare `/issues/<number>` or
  `/pull/<number>`.
- `name`: an optional local check. Terms come from `$DEV_LOOP_NAME_LIST`, else
  `${XDG_CONFIG_HOME:-$HOME/.config}/agent-ops-kit/docs-name-list`. The file is
  untracked, one term per line, with blank lines and `#` comments ignored. Each
  term is a case-insensitive fixed string. A missing file, or a file with no
  terms, prints one `name-list SKIP` row and the check continues. The check
  never prints a term.

A hit row looks like `DS   docs/topic.md:12   FAIL   phase: ...`. The summary
row counts checked files and hits. With `--strict`, any hit exits 1; without
it, the rows are advisory and the exit stays 0.

Exceptions live under `docs_sweep.exceptions`. Each entry needs an exact
repository-relative `path` (no glob characters) and a one-line `reason`. An
entry may also carry:

- `pattern`: an anchored ERE that starts with `^`, matched against one whole
  line. Only matching lines are excused.
- `rules`: any of `phase`, `link`, and `name`. The default is all three.

Without `pattern`, the whole file is excused for the listed rules. Reserve that
form for an evidence ledger or a license-like file. Invalid config exits 2 with
a message naming the failing field.

CI runs the check with `--strict` and no name list, so the name rule SKIPs. The
implementation lives in
[`../../scripts/lib/docs-sweep.sh`](../../scripts/lib/docs-sweep.sh) so the
entry script stays small.

### agent-git

`--check agent-git` fails when an agent-facing kit doc tells a worker to run a
mutating git command or to open a pull request. Docs can drift, so CI should
fail when a leftover instruction reappears instead of relying on review.
The in-scope paths and command patterns live in
[`../../policy/rules`](../../policy/rules). See
`scripts/dev-loop-gate.sh --help` for HOW.

### prose-dashes

`--check prose-dashes` enforces the CONTRIBUTING.md humanizer rule mechanically,
so reviews do not spend time on em dashes and en dashes in prose. It skips
fenced and inline code, and it never reads a URL or the network. CI runs it
with `--strict`. See `scripts/dev-loop-gate.sh --help` and
[`../../scripts/lib/md-hygiene.sh`](../../scripts/lib/md-hygiene.sh).

### md-links

`--check md-links` enforces the AGENTS.md rule that a split or a heading move
updates every cross-link. It checks relative paths and Markdown heading anchors
in tracked files, not external URLs, so it needs no network. CI runs it with
`--strict`. See `scripts/dev-loop-gate.sh --help` and
[`../../scripts/lib/md-hygiene.sh`](../../scripts/lib/md-hygiene.sh).

### docs-usage-dup

`--check docs-usage-dup` stops a doc from copying a script's `--help`: pasted
help blocks, usage lines, and exit-code tables. Docs carry WHY and a pointer;
HOW stays in each script's `--help`. The check reads help from an explicit
script list in
[`../../scripts/lib/docs-usage-dup.sh`](../../scripts/lib/docs-usage-dup.sh).

A narrow opt-out exists. Put `<!-- docs-usage-dup:allow -->` on its own line
before a fenced code block to excuse that block; add
`<!-- docs-usage-dup:end -->` on its own line to excuse a region instead. Do
not use it to keep copied help.

The match rules, the script list, and the strict exit behavior are in
`scripts/dev-loop-gate.sh --help` and the library. CI runs the check with
`--strict`.

### model-ids

`--check model-ids` keeps unverified model ids out of
[`../agent-config.example.json`](../agent-config.example.json). A wrong id
looks plausible in review and only fails when an agent starts, so every
non-null lane model must appear in
[`../agent-config.verified-model-ids.txt`](../agent-config.verified-model-ids.txt)
and every null entry needs a TODO in its `_comment`. Add an id to the
list only after a run record or the vendor's model list confirms the
exact string; until then the entry stays null. The `lane.verified` and
`lane.use` records are data in [`../../policy/rules`](../../policy/rules).
CI runs it with `--strict`. See `scripts/dev-loop-gate.sh --help` and
[`../../scripts/lib/model-ids.sh`](../../scripts/lib/model-ids.sh).

The check also compares a PR Model line with the model id recorded from the
agent run output, so a hand-typed or stale line fails instead of passing
review. That comparison is a hard fail (exit 1) even without `--strict`. The
recorded id is what actually ran, not the id the command requested. Flags and
rows are in `scripts/dev-loop-gate.sh --help`; the adapter side is in
[`../../docs/goat-adapter.md`](../../docs/goat-adapter.md).

Launcher argument handling stays in CI so a dropped, split, or reinterpreted
argument fails CI instead of review:
[`../../scripts/tests/test_arg_boundaries.sh`](../../scripts/tests/test_arg_boundaries.sh).

### model-check-required

`--check model-check-required` decides whether a model review may be skipped
(fail closed: unreadable diff or missing base is REQUIRED). Rules live in
[`../../policy/rules`](../../policy/rules); run `--check model-check-required --help` for HOW.

### model-check-fresh

`--check model-check-fresh` fails closed unless the latest result matches the
live PR head and same UTC day; run `--check model-check-fresh --help` for HOW.

### pr-state

`--check pr-state` reads one pull request through the GitHub CLI and prints its
live state. Together with `deploy-hash`, it is a named check that uses the
network. It is not a CI step; run it before a completion report instead.

```bash
scripts/dev-loop-gate.sh --check pr-state --pr <number> [--gh-repo <owner/repo>] \
  [--expect-head <sha>] [--strict]
```

- `--pr <number>` or `DEV_LOOP_PR` is required. A missing or non-numeric number
  exits 2. The environment variable is read only when `--pr` is absent.
- `--gh-repo <owner/repo>` passes `-R` to `gh`, so a checkout without a remote
  still works. Without it, `gh` infers the repository from `--repo` and runs
  inside that checkout. An empty value exits 2.
- `--expect-head <sha>` or `DEV_LOOP_EXPECT_HEAD` is a full or short head SHA
  prefix of at least 7 hexadecimal characters. A mismatch is a FAIL row with
  `live head <x> != expected <y>; re-read before reporting`. The environment
  variable is read only when `--expect-head` is absent.
- An explicitly passed empty value for `--pr`, `--gh-repo`, or `--expect-head`
  exits 2. It never falls back to the environment.
- `gh` and `jq` must be installed. A missing command exits 3. A `gh` failure
  exits 3 and prints the first stderr line prefixed `dev-loop-gate: gh failed:`.
  `gh` exiting 0 with empty, whitespace-only, `null`, or other non-pull-request
  output exits 3 with `dev-loop-gate: could not read the gh JSON output` and
  prints no rows.

The check calls `gh pr view <N> [-R <slug>] --json
number,state,isDraft,headRefOid,mergeable,mergeStateStatus,statusCheckRollup,url`
and prints one row per field:

| Row | PASS when | Action |
| --- | --- | --- |
| `state` | Always | `OPEN`, `MERGED`, or `CLOSED` |
| `draft` | Always | `true` or `false` |
| `head` | Expected head matches, or no expectation | Short head SHA |
| `mergeable` | Always | Value, or `GitHub still computing; re-run later` for `UNKNOWN` |
| `checks` | No failing check | `success N`, `pending N`, or `no checks` |
| `fetched` | Always | UTC timestamp of the read |

A failing check makes the `checks` row FAIL. A completed check with a
`STALE` conclusion counts as a failure, the same as `FAILURE` or `TIMED_OUT`.
Without `--strict` a FAIL row is advisory and the exit code stays 0. With
`--strict` any FAIL exits 1. The `mergeable` row never fails, even while GitHub
computes it.

### deploy-hash

`--check deploy-hash` waits for a deployed asset hash to change. It reads a
public URL and compares one value with a baseline that the operator recorded
before the deploy. The helper never runs a deploy or a smoke test.

Record a baseline before the deploy, then wait after it:

```bash
baseline="$(scripts/dev-loop-gate.sh --check deploy-hash \
  --url https://example.com/ --print-current)"
# deploy here
scripts/dev-loop-gate.sh --check deploy-hash \
  --url https://example.com/ --baseline "$baseline"
```

Run `scripts/dev-loop-gate.sh --help` for the deploy-hash flags, their
defaults, and the bundle pattern. These flags work only with
`--check deploy-hash`; any other use exits 2.

`--print-current` exits 0 and prints one value. It exits 3 when the value
cannot be read. Wait mode prints one PASS row when the value differs from the
baseline. Elapsed time is the sum of the poll intervals. At the timeout it
prints one FAIL row:
`no change after <n>s; do not run the live smoke yet`. Fetch errors are retried
until the timeout. When every attempt fails, the FAIL row names the source
error. Without `--strict` a FAIL row exits 0; with `--strict` it exits 1.

Sources:

- `html` fetches the page and takes the first match of the bundle pattern,
  sorted and unique. A page with no match counts as a fetch failure.
- `etag` sends a HEAD request and reads the `ETag` header. Quotes and a `W/`
  prefix are removed.

The helper sends no credentials, cookies, or custom auth headers, and it never
reads a token environment variable.

To add a source, define `deploy_hash_source_<name>` in
[`../../scripts/lib/deploy-hash.sh`](../../scripts/lib/deploy-hash.sh). It takes
the URL as its only argument, prints one value on stdout, and returns non-zero
on failure. Then pass `--source <name>`.

`DEV_LOOP_SLEEP_CMD` replaces the sleep command. It is a test hook; keep the
default outside tests.

`deploy-hash` is not a CI check. A live smoke after a deploy still needs the
maintainer's separate approval.

### loop-intake

`--check loop-intake` validates a target-repository Issue body file
(`--issue-file`) against the Why / Done-when contract and rejects forbidden How
headings (fail closed: exits 1 with or without `--strict`). See
[`../../docs/loop-intake-issue.md`](../../docs/loop-intake-issue.md) and
[`../../scripts/lib/loop-intake.sh`](../../scripts/lib/loop-intake.sh).

### checkable-pr

`--check checkable-pr` answers in one call whether a pull request is checkable:
open, a draft, still at the expected head, with finished green CI, and a model
check comment posted on the pull request for that head on the current UTC day.
It runs `pr-state` and `model-check-fresh` for the same pull request and head.
Like them, it reads the pull request through the GitHub CLI and is not a CI
step. Flags, the reason list, and exit codes are in `--check checkable-pr --help`.

- Fail closed: any not-checkable result exits 1 with or without `--strict`. The
  final row `checkable-pr` is `PASS checkable`, or `FAIL <reason>` with exactly
  one reason, so a caller can branch on it without re-deriving the join.
- `--expect-head` (or `DEV_LOOP_EXPECT_HEAD`) is required. A checkable claim is
  bound to one head, so an unbound call exits 2.
- `--run` exits 2 for this check. A local model-check record never counts, only
  a comment posted on the pull request does.
- `--check loop-intake --issue-file` stays the Issue intake check
  ([`loop-intake`](#loop-intake)), and the unattended loop that chains the two
  is tracked in kit #162. This check does not start a loop or send anything.

Tests: [`../../scripts/tests/test_checkable_pr.sh`](../../scripts/tests/test_checkable_pr.sh).

### gate.config.json

```json
{
  "line_cap": {
    "default": 500,
    "exceptions": []
  },
  "docs_sweep": {
    "exceptions": []
  }
}
```

- `default` is a positive integer line cap.
- `exceptions` is an ordered list. The first matching entry wins.
- An entry has exactly one of `path` (an exact repository-relative path) or
  `pattern` (an anchored ERE), plus a positive integer `cap` and a non-empty
  one-line `reason`.
- A `pattern` must start with `^` and end with `$`. Do not use broad globs such
  as `.*` or `**`.
- Ship the repository with `exceptions: []`. The cap is a guardrail, not an
  allowlist.

`docs_sweep.exceptions` uses the schema under [docs-sweep](#docs-sweep). Consumer
repos can scope Markdown scans and set `model-ids` paths via config or flags;
see `--help` for HOW. Invalid config exits 2, naming the failing field.

## Related

- [`RUBRIC.md`](RUBRIC.md): two-tier labels behind the ambiguous rows.
- [`CHECKLIST.md`](CHECKLIST.md): the one-page operator pass.
- [`../retro/README.md`](../retro/README.md): RETRO marker and ingest contract.
