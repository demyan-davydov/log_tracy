# Log Tracy Workflows Index

## Overview

Each file describes one recurring process end to end, for developers and agents alike. Load a
workflow only when the task is that process. In Claude Code most of them are skills too
(`.claude/skills/`, named in brackets), each lens of the review runs in its own agent
(`.claude/agents/`); the skills only point here.

## Workflows

- Branches, commits, merges, stories, and what an agent does on its own: `.ai/workflows/git.md`
- Reviewing a change or a plan by lenses (rules, architecture, clarity, performance and
  threads, UX): `.ai/workflows/review.md`, a file per lens (`review-rules.md`,
  `review-architecture.md`, `review-clarity.md`, `review-performance.md`, `review-ux.md`)
  (`/review`; agents `rules-reviewer`, `architecture-reviewer`, `clarity-reviewer`,
  `performance-reviewer`, `ux-reviewer`)
- Checking whether the written requirements contradict each other (not a change; only on
  request): `.ai/workflows/check-requirements.md` (agent `requirements-auditor`)
- Adding a log format or a variant: `.ai/workflows/add-format.md` (`/add-format`)
- Adding a call from the script to the backend, or a file to `resources/`:
  `.ai/workflows/add-backend-call.md` (`/add-backend-call`)
- Releasing a new version (`VERSION`, push, green CI, tag): `.ai/workflows/release.md`
  (`/release`)
- Updating the Sciter library: `.ai/workflows/update-sciter.md` (`/update-sciter`)
- A screenshot of the app, a dialog in scapp, driving the app through the debug channel:
  `.ai/workflows/preview-ui.md` (`/screenshot`, `/app`)
- Changing the project's web page, retaking its films and pictures: `.ai/workflows/site-screenshots.md`
