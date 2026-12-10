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
| Merged pull requests | `lane-tally.sh collect` (uses `gh`) | Number, body, merge time, closing Issue |
| Issue body | Same command, one read per closing Issue | The recommended lane |
| Events | v1 NDJSON files from [the event stream](event-stream.md) | The actual lane and the outcome |
| Aliases | Optional TSV file kept by the consumer | Maps free wording to lane ids |

`collect` is the only step that touches the network. `tally` is offline, so
the same file always gives the same rows.

## Make a pull request tallyable

1. In the Issue, put a `Lane: <lane-id>` line in the section headed
   "Recommended lane". Text after the first `;` on that line is ignored.
2. Record the actual lane in one of two ways. A launcher that emits v1 events
   with `lane` and `pr` (or `issue`) needs nothing more. Otherwise put one
   `Lane: <lane-id>` line in the pull request body; the last such line wins.
3. A lane id is 1 to 64 characters of `[a-z0-9._:/-]`, compared without regard
   to letter case.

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
separated by tabs. A summary block follows with the counts and the match rate
(`match` divided by `match` plus `mismatch`). `--format summary` prints only
the summary, which is the part a periodic lessons report needs.

## Limits

- The tally reports whether the recommendation was followed, not whether it was
  right. A mismatch is a prompt to look, not a verdict on either lane.
- Rows carry lane ids only. Free text from Issue or pull request bodies is never
  copied into the output.
- With several closing Issues, the lowest number is read.
