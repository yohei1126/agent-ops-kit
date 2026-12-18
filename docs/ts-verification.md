# TypeScript and JavaScript verification workflow

A TypeScript or JavaScript repository gets deterministic checks from one reusable
workflow, so an LLM code review has less left to find. The workflow is
[`../.github/workflows/ts-verify.yml`](../.github/workflows/ts-verify.yml). It runs
[`../scripts/ts-verify.sh`](../scripts/ts-verify.sh) one stage at a time, checked out from the
same commit as the workflow, so the same commands run on a workstation.

## Call the reusable workflow

The workflow is callable only through `workflow_call`. A consuming repository adds a
thin workflow:

```yaml
name: TypeScript verify

on:
  push:
    branches:
      - main
  pull_request:

permissions:
  contents: read

jobs:
  verify:
    uses: <maintainer>/agent-ops-kit/.github/workflows/ts-verify.yml@<kit-commit-sha>
    with:
      working-directory: .
      fast-check: true
```

Replace `<maintainer>` with the maintainer's repository namespace and `<kit-commit-sha>`
with a full commit SHA of this repository. Pinning to a full SHA keeps the workflow
and the script it checks out on the same commit.
Require the check named `ts verification` in branch protection. It is the verdict
job, and it fails unless every enabled job succeeded.

The consuming repository needs a committed `.nvmrc` (or another file readable by
`actions/setup-node`) and a committed lockfile. The default `node-version-file` is
`.nvmrc`. A project in a subdirectory can point both inputs at that subdirectory.

## Default gates

These always run.

| Stage | Command or contract | Fails when |
| --- | --- | --- |
| `setup` | `npm ci` | The lockfile is missing, stale, or cannot install |
| `typecheck` | `node_modules/.bin/tsc --noEmit --strict` | TypeScript is not a dependency or any strict type error remains |
| `lint` | the package manager runs `scripts.lint` | The script is missing or exits non-zero |
| `format` | the package manager runs `scripts.format:check` | The script is missing or exits non-zero |
| `test` | the package manager runs `scripts.test` | The script is missing or any test fails |

Dependency licenses: see `scripts/license-check.sh --help`.

The static stages run in one job and each runs even after an earlier one fails,
so one run lists every failure. `lint` and `format:check` are deliberate project
contracts: a consumer can use ESLint, Prettier, Biome, or another pinned local tool.
Use local dev dependencies, not a floating `npx` download.

`npm` is the default package manager. It requires `package-lock.json` and installs
with `npm ci`, which fails when the lockfile and `package.json` disagree. `pnpm`
and `yarn` are also accepted. They use exact `packageManager` pins through
corepack and require `pnpm-lock.yaml` or `yarn.lock`; Yarn means Yarn 2 or newer.
The local tools are expected in `node_modules`, so Yarn Plug'n'Play is outside this
workflow's small contract.

## Opt-in gates

Each is off by default.

| Input | What runs | Notes |
| --- | --- | --- |
| `fast-check` | the test script with `FC_NUM_RUNS` set from `fast-check-runs` (default 256) | Fails when `package.json` does not list `fast-check`, so a switch that does nothing cannot pass |
| `mutation` | `node_modules/.bin/stryker run` with a generated JSON config | Fails when `package.json` does not list `@stryker-mutator/core`. The default break threshold is 100, so a surviving mutant fails the job |

Property tests normally live in the same test suite and use `fast-check`. The
separate job reruns that suite with a deterministic case count. fast-check does not read
`FC_NUM_RUNS` by itself, so a project applies it in its test setup, for example
`fc.configureGlobal({ numRuns: Number(process.env.FC_NUM_RUNS ?? 100) })`.

Stryker behavior belongs in the consumer's committed JSON Stryker configuration:
the files mutated, test runner, timeouts, and reporters. The workflow reads the first
supported JSON config (`stryker.conf.json`, `.stryker.conf.json`, `stryker.config.json`,
or `.stryker.config.json`) and writes a temporary copy whose complete `thresholds`
object uses `mutation-break` as `break`. Existing `high` and `low` values are kept;
otherwise the Stryker defaults are used. Keep `mutation-break` high. A lower value is
useful only while an existing project is removing surviving mutants.

The override is implemented only for JSON so the transformation is deterministic and
does not evaluate configuration code. Use `stryker.config.json` when enabling the
mutation job.

## Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `working-directory` | `.` | Directory with the Node project |
| `node-version-file` | `.nvmrc` | File passed to `actions/setup-node` |
| `package-manager` | `npm` | `npm`, `pnpm`, or `yarn` |
| `fast-check`, `fast-check-runs` | `false`, `256` | See above |
| `mutation`, `mutation-break` | `false`, `100` | See above |

Inputs reach shell code only through environment variables. The script checks each
value against a narrow character set and exits with status 2 on a bad one before it
runs a command.

## Fail-closed behavior

- A stage whose command exits non-zero fails the job. A missing tool, lockfile,
  dependency, or package script fails it too.
- The verdict job runs even when another job fails, and fails unless every enabled
  job is `success`. A skipped enabled job, a cancelled job, or a job that ran
  although its input was off all fail the verdict.
- Every stage writes a `PASS`, `FAIL`, or `SKIP` line to the job summary.

## Run it locally

```bash
scripts/ts-verify.sh --stage setup --dir path/to/project
scripts/ts-verify.sh --stage typecheck --dir path/to/project
scripts/ts-verify.sh --stage lint --dir path/to/project
scripts/ts-verify.sh --stage format --dir path/to/project
scripts/ts-verify.sh --stage property --dir path/to/project --fast-check-runs 64
scripts/ts-verify.sh --stage mutation --dir path/to/project --mutation-break 100
```

Run `scripts/ts-verify.sh --help` for the stages and flags. The tests are
`scripts/tests/test_ts_verify.sh` and `scripts/tests/test_ts_verify_workflow.sh`.
CI also calls the reusable workflow on a fixture project with every opt-in gate on.
