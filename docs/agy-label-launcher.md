# Label-triggered launcher for the local agy CLI

[`scripts/agy-label-launch.sh`](../scripts/agy-label-launch.sh) lets the
maintainer start the official agy CLI on one Issue by adding a label after
reviewing that Issue. A launchd agent (or cron) runs it every few minutes. Each
launch handles at most one Issue and stops at a draft pull request; the
maintainer reviews, marks ready and merges.

Nothing starts when an Issue is opened. GitHub Actions self-hosted runners are
not used, because fork pull requests on a public repository could run code on
the maintainer's machine. Polling opens no inbound port and needs only a
read-only token.

## When a run starts

The launcher lists open Issues carrying the label (default `agent:agy`),
oldest first, and starts agy for the first one that passes every check:

| Check | Otherwise |
| --- | --- |
| The latest `labeled`/`unlabeled` event for the label is `labeled` | skipped |
| That event's actor is in `ALLOWED_ACTORS` | `refused-actor` |
| `state.tsv` has no row for (repository, Issue, label event id) | skipped silently |
| No open pull request uses branch `agent/issue-N` or mentions `#N` (no digit after it) | `skipped-open-pr` |
| The label was not applied while the Issue was being opened (30 seconds) | `refused-labeled-at-creation` |
| Neither body nor title changed after the label event | `refused-edited-after-label` |
| The body has a `## Done when` line | `refused-no-done-when` |

Refusals and skips are recorded against the label event, so they are not
retried. To retry, remove the label and add it again after review; that is a
new event.

GitHub records a label added with a personal token as that person. The actor
check therefore cannot tell the maintainer from a tool using the maintainer's
token. A tool may add the label only for an Issue the maintainer approved by
number, and should keep its own record of that approval.

## What a run does

1. Takes a `mkdir` lock under `STATE_DIR`, so one launch (and one agy session)
   runs at a time.
2. Writes `runs/<run-id>/meta.tsv` before agy starts.
3. Fetches the base branch in the clone `WORK_ROOT/<repo>` and adds the
   worktree `WORK_ROOT/<repo>-issue-N` on a new branch `agent/issue-N`.
4. Writes the Issue text to `.agy-issue/brief.md` inside the worktree. The
   prompt is fixed text that names that file and treats it as data.
5. Generates per-run settings from
   [`scripts/templates/agy-issue-settings.json`](../scripts/templates/agy-issue-settings.json)
   with the worktree as the only write root, and checks them with
   [`scripts/lib/agy-settings-check.sh`](../scripts/lib/agy-settings-check.sh).
6. Starts agy through
   [`scripts/lib/launch-run.sh`](../scripts/lib/launch-run.sh) (one retry on
   empty output, a headless auto-deny or a stall) as
   `env -i HOME PATH TMPDIR=/tmp [USER LOGNAME] agy -p <prompt> --new-project
   --mode auto --sandbox --settings <file> --output-format json
   --print-timeout <N>m`. agy gets no GitHub token and never sees
   `--continue` or `--dangerously-skip-permissions`.
7. Requires JSON `status` `SUCCESS` (a soft-denied tool still exits 0), an
   unchanged worktree `.git` file, and at least one change. It removes
   `.agy-issue/`, stages, and refuses the change when a staged path matches
   `.github/`, `.git`, `.gitmodules`, `.gitattributes`, `.env`, `secret`,
   `.pem`, `.key`, `.p12` or `AGY_LABEL_FORBIDDEN_EXTRA_RE`, holds a control
   character, or is a nested repository (gitlink).
8. Commits with hooks, fsmonitor, external diff and submodule recursion
   disabled, with `#`, backticks and at signs removed from the Issue title in
   the commit message and PR title, pushes only
   `agent/issue-N` with the write token, and opens a draft pull request with
   `Closes #N` and an `## Agent notes` section. agy's three notes (instruction
   files and skills opened, text ignored or in the way, rules a lint or test
   could replace) are shown in a code block with backticks and at signs
   replaced, so they cannot leave the block, mention anyone or close other
   Issues.

The launcher never edits labels, never comments, never marks a pull request
ready, never merges and never pushes to the base branch. On an error it keeps
the worktree for inspection; remove it before relabeling.

## Records

Under `STATE_DIR` (default `~/.agent-ops/agy-label`, outside `WORK_ROOT`):

- `state.tsv`: tab-separated, no header. Columns: `OWNER/REPO`, Issue number,
  label event id, result, UTC time, pull request URL (may be empty).
- `runs/<run-id>/meta.tsv`: exactly two lines, `repo<TAB>OWNER/REPO` and
  `issue<TAB>N`. Other watchers match runs by these lines.
- `runs/<run-id>/`: brief, prompt, settings, agy output, notes and PR body.
- `launcher.log`: one line per decision.

## Install on the maintainer's machine

1. Create the label on the repository (for example
   `gh label create agent:agy --description "A maintainer-reviewed Issue that the local agy launcher may take"`).
2. Protect the base branch: require a pull request, block force pushes and
   deletions, with an empty bypass list.
3. Create two fine-grained tokens for that repository only. Poll: Issues,
   Pull requests and Metadata read. Write: Contents and Pull requests write.
   Save them as `~/.agent-ops/tokens/poll.token` and `write.token` with
   `chmod 600`.
4. Clone the target repository into `WORK_ROOT/<repo>` (default
   `~/agy-work/<repo>`) with origin `https://github.com/OWNER/REPO`.
5. Keep a separate checkout of this kit at a reviewed commit outside
   `WORK_ROOT`. The launcher refuses to run from inside `WORK_ROOT`.
6. Sign in to agy once interactively and set AI credit overages to Never.
7. Copy
   [`templates/agy-label-launcher/wrapper.sh.example`](../templates/agy-label-launcher/wrapper.sh.example)
   and
   [`templates/agy-label-launcher/launchd.plist.example`](../templates/agy-label-launcher/launchd.plist.example),
   fill in every `CHANGE_ME`, and load the plist with `launchctl bootstrap`.
8. Run the wrapper once by hand with no labeled Issue; the log should say
   `idle: nothing to launch`. Then run it once with `--dry-run` appended to the
   launcher line (or `DRY_RUN=1`) after labeling a small test Issue.

## Tests

[`scripts/tests/test_agy_label_launch.sh`](../scripts/tests/test_agy_label_launch.sh)
stubs gh and agy, uses a local bare repository as the remote, and runs on
Linux and macOS `/bin/bash` 3.2 in the review-gates workflow.
