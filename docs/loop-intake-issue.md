# Target-repository Issue contract for the unattended loop

Every target-repository Issue that enters the unattended development loop must
state why the work is mandatory and what counts as solved, and it must not
prescribe how to solve it. A low-priority or nice-to-have problem gets no
Issue.

Use the reusable English template at
[`../templates/loop-intake/ISSUE.md`](../templates/loop-intake/ISSUE.md). Any
consumer repository can adopt this template and check without copying
operator-specific process.

## Required and optional sections

Headings are level-2 Markdown headings (`##` followed by a space), matched
case-insensitively after trimming whitespace. Headings inside fenced code
blocks are ignored.

- **`## Why`** (required; `## Why it must be solved` is also accepted): one
  short paragraph stating why the problem must be solved now and what fails or
  stays blocked without it. Do not open an Issue for low-priority or optional
  work.
- **`## Done when`** (required): a bullet list (a line starting with `-` or
  `*` followed by a space) of checkable outcomes that prove the problem is
  solved. Each bullet must contain text after the marker.
- **`## Recommended lane / model / agent`** (optional): a routing hint from the
  maintainer. It never replaces Why or Done when, and it is not a place to
  describe how to solve the problem.

## Forbidden How headings

An Issue entering the unattended loop defines the problem and acceptance
criteria, never the implementation plan. The check rejects any level-2
heading (case-insensitive, outside fenced code blocks) whose trimmed text
matches:

- `how`
- `how to solve`
- `how to implement`
- `steps`
- `implementation`
- `implementation plan`
- `approach`
- `proposed approach`
- `solution`
- `proposed solution`
- `plan`

## Run the check

Run the mechanical check on a local Issue body file:

```bash
scripts/dev-loop-gate.sh --check loop-intake --issue-file path/to/issue.md
```

The check uses local files only, makes no network calls, and reads no secrets.
The implementation lives in
[`../scripts/lib/loop-intake.sh`](../scripts/lib/loop-intake.sh).

## Fail-closed reasons

Each violation prints one line in the form `FAIL <reason>: <detail>`, followed
by `FAIL loop-intake: <N> finding(s)`. A passing body prints `PASS loop-intake`.

- `missing-why`: no `## Why` (or `## Why it must be solved`) heading is present.
- `empty-why`: the Why section has no non-blank content lines.
- `missing-done-when`: no `## Done when` heading is present.
- `empty-done-when`: the Done when section has no bullet line starting with
  `-` or `*` followed by a space and then text.
- `prescribes-how`: a level-2 heading matches one of the forbidden How
  headings. The output reports the heading text and line number.

## Structural limit

This check is structural. It looks only at level-2 headings. It detects
missing or empty sections and forbidden How headings, and it cannot judge
whether prose inside `## Why` or `## Done when` hides an implementation
recipe, or whether a How heading is written at another heading level. The
maintainer reviews prose before selecting an Issue for the unattended loop.

## Exit codes

- `0`: PASS.
- `1`: FAIL on one or more rules, with or without `--strict` (fail closed).
- `2`: usage error, or `--issue-file` is absent or unreadable.
