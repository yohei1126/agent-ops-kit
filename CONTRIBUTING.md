# Contributing

Thanks for helping improve these multi-agent and Grok Bot operations
practices. Most contributions change English Markdown; a change to a script,
template, or check also updates its tests.

## How to suggest a change

1. Fork the repository, or use a branch if you have write access.
2. Edit the relevant topic file under `docs/`.
3. Keep the change generalized: useful to other operators and not tied to one
   person's setup.
4. Keep every Markdown file at 500 lines or fewer (see
   [Keep Markdown files at 500 lines or fewer](#keep-markdown-files-at-500-lines-or-fewer)).
5. Run the English prose review on every file you changed (see
   [Review English prose before every PR](#review-english-prose-before-every-pr)).
6. Open a pull request against `main` with an English title and body that
   explain why the change helps ops hygiene or token cost.
7. Do not merge your own PR unless maintainers ask you to. Review may refine
   wording for a wider audience.

## Review English prose before every PR

Every pull request that adds or changes English Markdown in this repo needs two
review passes before it is opened. Run them again before each later push that
changes English prose. The requirement applies to people and to bots that open
or update PRs.

1. Structure review for English technical writing:
   - Open each document and section with the problem or the rule, not with
     background.
   - Use sentence-case headings that name the topic or claim.
   - Keep paragraphs short and actionable, with one idea each.
2. Humanizer pass to remove AI writing tells:
   - Cut staged contrasts ("not X but Y"), one-line closers that repeat the
     point, lists of three that exist only for rhythm, inflated words such as
     "pivotal" or "robust", and chatbot residue such as "I hope this helps".
   - Do not use em dashes or en dashes in prose. `--check prose-dashes` in
     `scripts/dev-loop-gate.sh` enforces it in CI.

Both passes change wording only. Keep every substantive rule and fact.

Use these published skills for the two passes (or an equivalent that
covers the same checks):

- Structure: the `english-tech-blog-structure` skill in the maintainer's
  agent-skills repository
- Humanizer (AI-tells pass):
  [blader/humanizer](https://github.com/blader/humanizer)
  (the pairing recommended by that structure skill)

Operators who keep named skills or saved prompts for these steps should run
those for the review.

## Keep examples generic

Contributors must keep examples generic. Prefer:

- "operator", "domain bot", "progress bot", "cost/ops bot"
- "document worker", "cloud coding agent"
- "shared durable notes", "shared workspace status files"
- "collaborative docs suite", "task app", "calendar"
- "monthly ops audit", "operator's shared assistant notes"
- the name pattern `Domain｜Role` (placeholders, not real display names)

Do not include:

- real names, employers, or family details
- billing amounts or subscription tiers
- customer or project names
- bot display names that identify an individual
- internal paths (for example home directories), email addresses, or city or
  move plans
- Drive folder IDs
- GitHub usernames or repositories that identify one person

If your draft needs a concrete illustration, invent a clearly fictional
placeholder such as `Domain｜Role` or `articles/YYYY-MM-DD-slug.md`. Do not
copy from a private workspace.

## Keep Markdown files at 500 lines or fewer

No Markdown file in this repository may exceed 500 lines. Split an oversized
file into topic files in the same PR and fix every cross-link.
`--check line-cap` and `--check md-links` in `scripts/dev-loop-gate.sh`
enforce both in CI.

Run `scripts/dev-loop-gate.sh --strict --check docs-sweep` to catch phase
labels, GitHub issue or pull links, and local name terms before you open a pull
request; see
[`templates/dev-loop/GATES.md`](templates/dev-loop/GATES.md#docs-sweep) for the
rules and the local name list.

## Style

- Write in English throughout: README, docs, and PR title and body.
- Prefer short, actionable rules over essays.
- Link related sections instead of duplicating long passages.
- Do not add Agent Skills `SKILL.md` folders. This repo is not a skills tree
  unless maintainers explicitly expand its scope.

## License

By contributing, you agree that your contributions are licensed under the
[Apache License 2.0](LICENSE).
