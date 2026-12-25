---
name: release
description: Release a new version of Log Tracy - bump VERSION, commit, push master, wait for green CI, tag v<VERSION> and push the tag. Use when the user asks to release a new version.
argument-hint: "[version]"
disable-model-invocation: true
---

Release a new version: $ARGUMENTS

1. Follow `.ai/workflows/release.md`. The version is the next one when none is given.
2. Report the version, the tagged commit, the CI runs (with what was rerun and why) and the
   link of the release.
