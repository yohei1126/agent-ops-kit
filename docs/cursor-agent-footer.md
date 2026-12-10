# Strip the cloud-agent pull request footer and commit trailer

Cursor cloud agents leave two artifacts behind. The pull request body comes
wrapped in `CURSOR_AGENT_PR_BODY` HTML comment markers, with a footer block of
cursor.com image links after the end marker. Every commit message on the
branch carries a `Co-authored-by` trailer that names the commit's own author,
so the trailer says nothing new. The maintainer then removes both by hand,
pull request after pull request, and the trailer cannot be removed after the
commit is pushed without rewriting history.

[`scripts/cursor-agent-footer.sh`](../scripts/cursor-agent-footer.sh) removes
both at a safe moment: the body on demand, the trailer before the commit
exists. The script never rewrites commit history. It never pushes, rebases,
amends, filters, or resets commits, and it has no flag that does.

## What gets removed

- A line that is exactly the begin or end body marker, wherever it appears.
  Content between the markers is never touched, so an unbalanced marker only
  loses its own line and the script never guesses at larger blocks.
- A line that starts with a `div` and carries cursor.com links with
  `cursor_ref=pr_footer`: the cloud-agent footer block.
- A `Co-authored-by` trailer in the last paragraph whose email matches the
  author email, ignoring letter case and a leading numeric prefix on a
  noreply address. A trailer naming someone else is kept, and a trailer
  outside the last paragraph is kept as body text.

Text with none of these comes out byte-for-byte unchanged, including
intentional trailing content such as `Closes #N`. When something is removed,
blank lines left over at the start or the end collapse, and the result ends
with exactly one newline. Unrelated HTML and prose are never touched.

## Clean or check text

```bash
scripts/cursor-agent-footer.sh --file body.txt > body-clean.txt
scripts/cursor-agent-footer.sh < body.txt > body-clean.txt
scripts/cursor-agent-footer.sh --check --file commit-msg.txt
```

The first two commands print the cleaned text and write nothing. `--check`
prints each finding with its line number and exits 1 when the text holds a
marker, a footer block, or a trailer that names the author, so a lane or a
pre-push step can fail on it. For the trailer comparison pass
`--author-email`; without it trailers are only reported, never removed.

## Update one pull request

```bash
scripts/cursor-agent-footer.sh --pr 7 --repo OWNER/REPO
scripts/cursor-agent-footer.sh --pr 7 --repo OWNER/REPO --apply
```

The first command is a dry run: it reads the body with gh, prints the cleaned
body, and changes nothing on GitHub. A body with nothing to clean is printed
byte-for-byte as read, including a missing trailing newline or CRLF line
endings, and `--apply` writes nothing for it. `--apply` reads the body again
before writing and refuses when it changed in between, so a concurrent edit is never
clobbered. The cleaned body reaches GitHub through a body file, never on the
command line. Nothing else is touched: the script never edits labels, posts
comments, marks a pull request ready, merges, or closes.

## Install the commit-msg hook

The hook form cleans the commit message file in place, so the redundant
trailer is gone before the commit exists and no history rewrite is ever
needed. Install it by hand; the script never installs itself.

Warning: a bare positional file argument is treated the same way, because git
passes the message file to the hook that way and the two cannot be told
apart, so `scripts/cursor-agent-footer.sh somefile` edits `somefile` in place
instead of printing to stdout, and the script warns on stderr before it does.
To clean a file to stdout without modifying it, use `--file PATH` as shown
under Clean or check text above.

```bash
mkdir -p .git/hooks
ln -s "$(pwd)/scripts/cursor-agent-footer.sh" .git/hooks/commit-msg
```

A copy works the same as a link. To keep hooks out of the checkout, point
`core.hooksPath` at a directory that holds the link instead. When a
commit-msg hook already exists, do not overwrite it: review the existing
hook and call this script from it.

In the hook form the author email comes from the commit author identity, and
comment lines and the scissors line stay intact, so the cleanup never fights
the editor template. Pass `--author-email` to compare against a different
address.

Run `scripts/cursor-agent-footer.sh --help` for the full flag list and exit
codes.
