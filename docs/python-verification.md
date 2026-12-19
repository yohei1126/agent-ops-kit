# Python verification workflow

A Python repository gets deterministic checks from one reusable workflow, so an
LLM code review has less left to find. The workflow is
[`../.github/workflows/python-verify.yml`](../.github/workflows/python-verify.yml). It runs
[`../scripts/python-verify.sh`](../scripts/python-verify.sh) one stage at a time, checked out from the
same commit as the workflow, so the same commands run on a workstation.

## Call the reusable workflow

The workflow is callable only through `workflow_call`. A consuming repository adds a
thin workflow:

```yaml
name: Python verify

on:
  push:
    branches:
      - main
  pull_request:

permissions:
  contents: read

jobs:
  verify:
    uses: yohei1126/agent-ops-kit/.github/workflows/python-verify.yml@<kit-commit-sha>
    with:
      working-directory: .
      requirements: requirements-dev.txt
      hypothesis: true
```

Replace `<kit-commit-sha>` with a full commit SHA of this repository. Pinning to a
full SHA keeps the workflow and the script it checks out on the same commit.
Require the check named `python verification` in branch protection. It is the verdict
job, and it fails unless every enabled job succeeded.

## Default gates

These always run.

| Stage | Command | Fails when |
| --- | --- | --- |
| `format` | `ruff format --check .` | Any file is not ruff-formatted |
| `lint` | `ruff check .` | Any lint rule in the project's ruff config fires |
| `typecheck` | `mypy --strict <mypy-target>` (default `.`) | Any type error, with `--strict` unless `mypy-strict` is `false` |
| `test` | `pytest` | Any test fails, or pytest finds no tests |

Dependency licenses: see `scripts/license-check.sh --help`.

The static stages (`format`, `lint`, `typecheck`) run in one job and each runs
even after an earlier one fails, so one run lists every failure. Rule sets,
line length, and mypy options come from the project's own `pyproject.toml`, so the
workflow adds no policy beyond `--strict`.

## Installing dependencies

The `install` stage runs `python -m pip install` for `ruff`, `mypy`, and `pytest`
(pinned by `ruff-version`, `mypy-version`, and `pytest-version` when set), then
`pip install -r <requirements>` when `requirements` is set, then `pip install -e .`
(with `extras`) when `install-project` is `true`. Mypy and pytest need the
project's own dependencies and type stubs, so list them in the requirements file or
the project extras.

## Opt-in gates

Each is off by default.

| Input | What runs | Notes |
| --- | --- | --- |
| `hypothesis` | `pytest --hypothesis-seed=<hypothesis-seed>` (default seed 0) | Runs the whole suite again with a fixed seed. Installs hypothesis. Fails when no `pyproject.toml`, `requirements*.txt`, `setup.cfg`, `setup.py`, `tox.ini`, or `Pipfile` lists `hypothesis`, so a switch that does nothing cannot pass. A fixed seed makes a failure reproducible |
| `mutants` | `mutmut run`, then `mutmut results` | Installs `mutants-version` (default `2.5.1`). A non-zero `mutmut run`, or any survived, timed out, or suspicious mutant in the results, fails. mutmut 2 needs a `tests` or `test` folder |

`mutants-paths` sets `--paths-to-mutate` (comma separated). When it is empty, mutmut
uses the project's own `[tool.mutmut]` or `setup.cfg` settings.

## Inputs

| Input | Default | Meaning |
| --- | --- | --- |
| `working-directory` | `.` | Directory with the Python project |
| `python-version` | `3.13` | Python for every job |
| `ruff-version`, `mypy-version`, `pytest-version` | empty | Tool versions. Empty means the latest release |
| `requirements` | empty | Requirements file, relative to the working directory |
| `install-project`, `extras` | `false`, empty | Run `pip install -e .` with these extras |
| `mypy-strict`, `mypy-target` | `true`, `.` | Pass `--strict`, and the path mypy checks |
| `hypothesis`, `hypothesis-seed` | `false`, `0` | See above |
| `mutants`, `mutants-version`, `mutants-paths` | `false`, `2.5.1`, empty | See above |

Inputs reach shell code only through environment variables. The script also
checks each option value against a narrow character set, except `--dir`, which
must be an existing directory, and exits with status 2 on a bad one before it
runs a command.

## Fail-closed behavior

- A stage whose command exits non-zero fails the job. A missing tool fails it too.
- The verdict job runs even when another job fails, and fails unless every
  enabled job is `success`. A skipped enabled job, a cancelled job, or a job that ran
  although its input was off all fail the verdict.
- Every stage writes a `PASS`, `FAIL`, or `SKIP` line to the job summary.

## Run it locally

```bash
scripts/python-verify.sh --stage format --dir path/to/project
scripts/python-verify.sh --stage typecheck --dir path/to/project --mypy-target src
scripts/python-verify.sh --stage hypothesis --dir path/to/project --hypothesis-seed 42
scripts/python-verify.sh --stage mutants --dir path/to/project --mutants-paths src
```

Run `scripts/python-verify.sh --help` for the stages and flags. The tests are
`scripts/tests/test_python_verify.sh` and
`scripts/tests/test_python_verify_workflow.sh`. CI also calls the reusable workflow
on a fixture project with every opt-in gate on.
