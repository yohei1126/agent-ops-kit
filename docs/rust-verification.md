# Rust verification workflow

A Rust repository gets deterministic checks from one reusable workflow, so an
LLM code review has less left to find. The workflow is
[`../.github/workflows/rust-verify.yml`](../.github/workflows/rust-verify.yml). It runs
[`../scripts/rust-verify.sh`](../scripts/rust-verify.sh) one stage at a time, checked out from the
same commit as the workflow, so the same commands run on a workstation.

## Call the reusable workflow

The workflow is callable only through `workflow_call`. A consuming repository adds a
thin workflow:

```yaml
name: Rust verify

on:
  push:
    branches:
      - main
  pull_request:

permissions:
  contents: read

jobs:
  verify:
    uses: yohei1126/agent-ops-kit/.github/workflows/rust-verify.yml@<kit-commit-sha>
    with:
      working-directory: .
      proptest: true
```

Replace `<kit-commit-sha>` with a full commit SHA of this repository. Pinning to a
full SHA keeps the workflow and the script it checks out on the same commit.
Require the check named `rust verification` in branch protection. It is the verdict
job, and it fails unless every enabled job succeeded.

## Default gates

These always run.

| Stage | Command | Fails when |
| --- | --- | --- |
| `fmt` | `cargo fmt --all -- --check` | Any file is not rustfmt-clean |
| `clippy` | `cargo clippy --all-targets -- -D warnings` | Any lint fires, tests and examples included |
| `check` | `cargo check --all-targets` with `-D warnings` in `RUSTFLAGS` | Any compiler warning |
| `unsafe` | Line scan of every `.rs` file outside `target/` | Unsafe code breaks `unsafe-policy` |
| `test` | `cargo test` | Any test fails |

Dependency licenses: see `scripts/license-check.sh --help`.

The static stages run in one job and each runs even after an earlier one fails,
so one run lists every failure.

## Unsafe policy

`unsafe-policy` takes one of three values.

- `forbid` (default): any `unsafe` keyword in code fails.
- `document`: each `unsafe` needs `SAFETY:` or `# Safety` on the same line or
  within the three lines above.
- `off`: skip the scan.

The scan reads lines. It drops a trailing `//` comment, and it does not parse block
comments or strings, so a string that contains the word fails closed and needs
rewording. A directory named `.agent-ops-kit` (the workflow's own checkout) is skipped.

## Opt-in gates

Each is off by default.

| Input | What runs | Notes |
| --- | --- | --- |
| `proptest` | `cargo test` with `PROPTEST_CASES` set from `proptest-cases` (default 256) | Fails when no `Cargo.toml` lists `proptest`, so a switch that does nothing cannot pass |
| `miri` | `cargo +<miri-toolchain> miri test` | Uses a nightly toolchain with the `miri` and `rust-src` components. Set `miri-flags` for `MIRIFLAGS`. Mark tests that need files or the network with `#[cfg(not(miri))]` |
| `mutants` | `cargo mutants` | Installs `mutants-version` with `--locked`. Any missed mutant, timeout, or failing baseline fails |

On a pull request, `mutants-in-diff` (default true) mutates only the lines the
pull request changed, which keeps the run short. A push or a `false` value mutates
everything. `mutants-file` limits the run to one glob and `mutants-timeout` sets the
per-mutant timeout in seconds.

## Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `working-directory` | `.` | Directory with the crate or workspace |
| `toolchain` | `stable` | Toolchain for the default gates, proptest, and mutants |
| `features` | empty | Comma or space separated cargo features |
| `all-features` | `false` | Pass `--all-features` |
| `locked` | `false` | Pass `--locked`, so a stale `Cargo.lock` fails |
| `unsafe-policy` | `forbid` | `forbid`, `document`, or `off` |
| `proptest`, `proptest-cases` | `false`, `256` | See above |
| `miri`, `miri-toolchain`, `miri-flags` | `false`, `nightly`, empty | See above |
| `mutants`, `mutants-version` | `false`, a pinned release | See above |
| `mutants-jobs`, `mutants-timeout`, `mutants-file`, `mutants-in-diff` | `2`, empty, empty, `true` | See above |

Inputs reach shell code only through environment variables. The script also
checks each value against a narrow character set and exits with status 2 on a
bad one before it runs a command.

## Fail-closed behavior

- A stage whose command exits non-zero fails the job. A missing tool fails it too.
- The verdict job runs even when another job fails, and fails unless every
  enabled job is `success`. A skipped enabled job, a cancelled job, or a job that ran
  although its input was off all fail the verdict.
- Every stage writes a `PASS`, `FAIL`, or `SKIP` line to the job summary.

## Run it locally

```bash
scripts/rust-verify.sh --stage fmt --dir path/to/crate
scripts/rust-verify.sh --stage clippy --dir path/to/crate --all-features
scripts/rust-verify.sh --stage unsafe --dir path/to/crate --unsafe-policy document
scripts/rust-verify.sh --stage mutants --dir path/to/crate --mutants-jobs 4
```

Run `scripts/rust-verify.sh --help` for the stages and flags. The tests are
`scripts/tests/test_rust_verify.sh` and
`scripts/tests/test_rust_verify_workflow.sh`. CI also calls the reusable workflow
on a fixture crate with every opt-in gate on.
