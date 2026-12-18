# Lane tally

Which lane an Issue recommended and which lane actually did the work is easy to
say and hard to aggregate when each bot has to remember to write it down. Across
61 merged pull requests no RETRO carried those lines. The lane record is
therefore built by machine, from data that already exists, by
[`scripts/lane-tally.sh`](../scripts/lane-tally.sh). A RETRO does not need to
carry lane lines.

## Inputs

| Input | Where it comes from | What the tally reads |
| --- | --- | --- |
| Merged pull requests | `lane-tally.sh collect` (uses `gh`) | Number, title, body, merge time, closing Issue |
| Issue body | Same command, one read per linked Issue | The recommended lane |
| Events | v1 NDJSON files from [the event stream](event-stream.md) | The actual lane and the outcome |
| Aliases | Optional TSV file kept by the consumer | Maps free wording to lane ids |

`collect` is the only step that touches the network. `tally` is offline, so
the same file always gives the same rows.

## Make a pull request tallyable

1. In the Issue, put a `Lane: <lane-id>` line in the section headed
   "Recommended lane". Text after the first `;` on that line is ignored.
   Put a chooser line in the same section, exactly `Chooser: machine-gate`
   or `Chooser: decision-model`. The key is read without regard to letter
   case, the value must match exactly, and leading whitespace and one list
   marker are allowed.
2. Record the actual lane in one of two ways. A launcher that emits v1 events
   with `lane` and `pr` (or `issue`) needs nothing more. Otherwise put one
   `Lane: <lane-id>` line in the pull request body; the last such line wins.
3. A lane id is 1 to 64 characters of `[a-z0-9._:/-]`, compared without regard
   to letter case.

## Issue links

`collect` links each merged pull request to one Issue and reads that Issue
for the recommended lane. Each collected record carries the link in `issue`
and the kind of reference that made it in `issue_ref`:

| `issue_ref` | Where the link comes from |
| --- | --- |
| `closing` | A closing reference reported by GitHub for this repository |
| `body` | A `#N` reference in the pull request body, such as `Part of #N`, `Implements #N`, or `Refs #N` |
| `title` | A `#N` reference in the pull request title, such as `(part of #N)` or `(#N)` |
| `none` | No reference; `issue` is `null` and `issue_body` is empty |

The kinds are tried in the order `closing`, then `body`, then `title`, and
the first kind that finds a reference wins. When the chosen kind names
several Issues, the lowest Issue number is used, the same rule as for
several closing Issues. Records written before `issue_ref` existed are still
read by `tally`, and `tally` output does not include `issue_ref`.

These are not treated as references:

- a reference to another repository, such as `owner/repo#N` or a full URL
  to an Issue or pull request in another repository;
- text inside an HTML tag, such as an anchor that a dependency update writes
  for a pull request in another repository;
- text in an inline code span or in a fenced code block;
- a quoted line, that is, a line whose first non-blank character is `>`;
- a number named as a pull request, such as `PR #N` or `pull request #N`.

A closing reference counts only when it points at this repository. `gh pr
list` reports that repository as `name` plus `owner.login`; a
`nameWithOwner` value is accepted too.

## Verdicts

| Verdict | Meaning |
| --- | --- |
| `match` | Recommended and actual are both lane ids and equal |
| `mismatch` | Both are lane ids and differ |
| `unmapped` | The recommended text is neither a lane id nor in the aliases file |
| `no-recommendation` | No closing Issue, or no "Recommended lane" section |
| `no-actual` | A usable recommendation exists but no actual lane was found |

The `result` column is the outcome of the latest `job.finished` or
`job.stopped` event for the pull request: `ok`, `failed`, `stopped`,
`stale`, or `unknown` when there is none.

## Aliases

Issues often name a lane in words. The aliases file maps each phrase, written
in lowercase exactly as it appears after `Lane:`, to a lane id. Copy
[`templates/lane-tally/aliases.example.tsv`](../templates/lane-tally/aliases.example.tsv)
and keep the real mapping with the rest of your private lane config; the kit
ships placeholder values only.

## Example

```sh
scripts/lane-tally.sh collect --repo example-owner/example-repo \
  --since 2026-02-01 --until 2026-02-07 --out merged.ndjson
scripts/lane-tally.sh tally --input merged.ndjson \
  --events events.ndjson --aliases aliases.tsv
```

Each row is `repo`, `pr`, `recommended`, `actual`, `result`, `verdict`,
`chooser`, separated by tabs. The last column is `machine-gate` or
`decision-model` when the Issue's chooser line has exactly that value; it is
`missing` when there is no Issue, no section, no chooser line, an empty value,
or any other value. A summary block follows with the counts and the match rate
(`match` divided by `match` plus `mismatch`). After the mismatch list, one
`chooser <name> <count> match <m> mismatch <n> match-rate <rate>` line is
printed for each of `machine-gate`, `decision-model`, and `missing`, always in
that order. `--format summary` prints only the summary, which is the part a
periodic lessons report needs.

## Limits

- The tally reports whether the recommendation was followed, not whether it was
  right. A mismatch is a prompt to look, not a verdict on either lane.
- Rows carry lane ids only. Free text from Issue or pull request bodies is never
  copied into the output.
- With several closing Issues, the lowest number is read.
- A body reference that names a pull request without saying so, such as
  `Supersedes #N` where `#N` is a pull request, is read as an Issue link,
  because Issues and pull requests share one number range.
