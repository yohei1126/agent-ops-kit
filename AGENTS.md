# Instructions for agents

Keep every Markdown file at 500 lines or fewer, and keep every cross-link
resolving to a path and heading that still exist. These checks enforce both,
and CI runs them:

- `scripts/dev-loop-gate.sh --strict --check line-cap`
- `scripts/dev-loop-gate.sh --strict --check md-links`
