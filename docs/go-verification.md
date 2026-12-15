# Go verification workflow

A Go repository gets deterministic checks from one reusable workflow, so an
LLM code review has less left to find. The workflow is
[`../.github/workflows/go-verify.yml`](../.github/workflows/go-verify.yml). It runs
[`../scripts/go-verify.sh`](../scripts/go-verify.sh) one stage at a time, checked out from the
same commit as the workflow, so the same commands run on a workstation.

## Call the reusable workflow

The workflow is callable only through `workflow_call`. A consuming repository adds a
thin workflow:

```yaml
name: Go verify

on:
  push:
    branches:
      - main
  pull_request:

permissions:
  contents: read

jobs:
  verify:
    uses: <maintainer>/agent-ops-kit/.github/workflows/go-verify.yml@<kit-commit-sha>
    with:
      working-directory: .
      fuzz: true
      rapid: true
```

Replace `<maintainer>` with the maintainer's namespace and `<kit-commit-sha>`
with a full commit SHA of this repository. Pinning to a full
SHA keeps the workflow and the script it checks out on the same commit. Require
the reusable-workflow check that ends in `/ go verification` in branch protection;
with the sample caller job it is `verify / go verification`. That is the verdict
job, and it fails unless every enabled job succeeded.

## Default gates

These always run.

| Stage | Command | Fails when |
| --- | --- | --- |
| `fmt` | `gofmt -l` on every `.go` file outside `vendor/`, `.git/`, and `.agent-ops-kit/` | Any file is not gofmt-clean; a module with no Go files also fails |
| `vet` | `go vet ./...` | Any vet diagnostic fires |
| `lint` | `golangci-lint run` with a strict explicit linter set | Any lint fires |
| `test` | `go test -race ./...` | Any test fails or the race detector fires |

The static stages run in one job and each runs even after an earlier one fails,
so one run lists every failure. `golangci-lint` is installed at the pinned
`lint-version` with `go install`; issue output is not truncated because both
issue-count limits are disabled.

The strict set starts with the standard correctness linters (`errcheck`, `govet`,
`ineffassign`, `staticcheck`, and `unused`) and adds correctness, error-handling,
security, and test-quality linters such as `bodyclose`, `contextcheck`,
`errorlint`, `exhaustive`, `forcetypeassert`, `gosec`, `nilerr`, `noctx`,
`rowserrcheck`, `sqlclosecheck`, `thelper`, and `wastedassign`. The exact set is
the `strict_linters` value in [`../scripts/go-verify.sh`](../scripts/go-verify.sh).
Because the tool version is pinned, the set cannot drift when a new linter release
appears. A repository `.golangci.yml` can still supply linter settings, but the
workflow always enables this baseline.

## Go toolchain

Every verification job uses the exact `go-version` input through the pinned Go
setup action, with caching disabled. The script exports `GOTOOLCHAIN` as the same exact
toolchain, so a `go.mod` toolchain line cannot silently replace it. A local run
defaults to `GOTOOLCHAIN=local`; pass `--toolchain auto` only when automatic
toolchain switching is intentional.

Commit `go.sum` with the module. Missing or inconsistent dependency sums fail
the normal Go commands instead of being repaired in place.

## Opt-in gates

Each is off by default.

| Input | What runs | Notes |
| --- | --- | --- |
| `fuzz` | `go test -run '^$' -fuzz '^NAME$' -fuzztime <fuzz-time>` once per fuzz target | Asks the Go toolchain to list the compiled fuzz targets in every package. Fails when no target exists, so a switch that does nothing cannot pass. `fuzz-time` is per target |
| `rapid` | `go test -race ./...` with `RAPID_CHECKS` set from `rapid-checks` (default 256) | Fails when the module's own `go.mod` does not list `pgregory.net/rapid` |
| `mutants` | `gremlins unleash` | Installs `mutants-version` with `go install`. The defaults require 100% test efficacy and 100% mutant coverage, and timed-out or errored mutants fail |

Test efficacy is the killed share of judged mutants. Mutant coverage is the
judged share of all mutants. The strict defaults mean a mutant that lived, was
not covered, timed out, or errored fails the job. The script translates the
gremlins exit code into a short summary reason.

On a pull request, `mutants-in-diff` (default true) passes the pull request base
commit to `gremlins --diff`, which keeps the run focused on changed code. A push
or a `false` value mutates the module. `mutants-workers` controls parallel
mutation runs.

## Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `working-directory` | `.` | Directory with the Go module |
| `go-version` | `1.27.5` | Exact Go version for every job |
| `lint-version` | `2.15.0` | golangci-lint version, without the leading `v` |
| `lint-timeout` | `5m` | golangci-lint analysis timeout |
| `fuzz`, `fuzz-time` | `false`, `30s` | See above |
| `rapid`, `rapid-checks` | `false`, `256` | See above |
| `mutants`, `mutants-version` | `false`, `0.8.0` | See above |
| `mutants-workers` | `2` | Parallel gremlins workers |
| `mutants-efficacy`, `mutants-coverage` | `100`, `100` | Mutation score thresholds in percent |
| `mutants-in-diff` | `true` | On pull requests, mutate only changed code |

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
scripts/go-verify.sh --stage fmt --dir path/to/module
scripts/go-verify.sh --stage vet --dir path/to/module
scripts/go-verify.sh --stage lint --dir path/to/module --lint-timeout 10m
scripts/go-verify.sh --stage test --dir path/to/module
scripts/go-verify.sh --stage fuzz --dir path/to/module --fuzz-time 1m
scripts/go-verify.sh --stage mutants --dir path/to/module --mutants-workers 4
```

Install the pinned tools locally when needed:

```bash
scripts/go-verify.sh --stage install-lint --dir path/to/module --lint-version 2.15.0
scripts/go-verify.sh --stage install-mutants --dir path/to/module --mutants-version 0.8.0
```

Run `scripts/go-verify.sh --help` for the stages and flags. The tests are
`scripts/tests/test_go_verify.sh` and
`scripts/tests/test_go_verify_workflow.sh`. CI also calls the reusable workflow
on a fixture module with every opt-in gate on.
