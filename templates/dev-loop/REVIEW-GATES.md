# Review gates

Two named checks of [`../../scripts/dev-loop-gate.sh`](../../scripts/dev-loop-gate.sh)
guard the model review loop. Both are deterministic, call no model, and
settle only what a script can decide.

- `review-ready` runs before a review starts, so the costliest step never
  spends its budget on a red build, a moving head, or a scriptable rule.
- `review-citations` runs before a review comment is posted. A cited
  `path:line` that does not exist at the reviewed head sends the author to
  the wrong place.

## Design decisions

- **Fail closed, not advisory.** Unlike the G2 to G7 rows, any FAIL exits 1
  even without `--strict`. A review on a red head, or a comment that points
  at a missing line, is wasted work, so there is no advisory mode to forget.
- **Evidence is settled once.** On PASS, `review-ready` writes a machine
  evidence block so the reviewer skips re-running the checks.
- **Citations are checked against HEAD**, not the work tree, so local edits
  cannot make a missing line look valid.
- **CI mode must not wait on itself.** A job that runs `review-ready` is
  pending while it runs, so only that job (or a short exact list) is
  ignored; any other pending or red check still fails. The built-in check
  list is specific to this repository, so CI mode needs an explicit one.
- **A missing comment is not a failure yet.** In CI mode `review-citations`
  skips until a model-check comment exists for the head, so it can share a
  workflow with the build. A caller may require the comment instead.
- **Caller rows record, they do not run.** A consumer's own results join the
  evidence block under a `caller:` prefix and never replace a kit row.

## How to run them

```bash
scripts/dev-loop-gate.sh --check review-ready --help
scripts/dev-loop-gate.sh --check review-citations --help
scripts/agent-launch.sh --help
```

The first two print rows and exit codes; the launcher help covers `"preflight"`.
