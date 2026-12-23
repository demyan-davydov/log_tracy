# Checking the Requirements Against Each Other

A check of the written requirements themselves: do any two of them contradict? A review
(`review.md`) checks a change against the rules; this checks the rules against each other. It
reports, it doesn't fix. In Claude Code it runs in the agent `requirements-auditor`.

When: on the user's request only. A whole run costs about 150 thousand tokens; a contradiction
that a change brings in is caught cheaper by the rules lens of the review (`review-rules.md`).

## Scope

The request names one of these; without a name it is the first.

1. **The rules between themselves.** Read whole: `AGENTS.md`, `.ai/INDEX.md`, every file of
   `.ai/rules/` and `.ai/workflows/`, `.ai/knowledge/INDEX.md`, `docs/ui-guidelines.md`,
   `.claude/agents/*.md` and `.claude/skills/*/SKILL.md`.
2. **An area** (the search, the filters, tabs, ...). Start from the requirements, not from the
   code: list the ones of the area that can be checked, compare them with each other, then find
   for each the test and the place in the code that answer for it. When there are too many,
   take those costliest to get wrong and list the rest as not checked. Read the assertions of
   the tests: a passing test can hold a behaviour a requirement forbids.
3. **A new requirement** given as text: that one against all the written ones.

The request may give more sources (notes of its author, for example): treat them as
requirements too and say which source each quote is from.

Not a side of a contradiction, only a help to learn what was decided and why:

- the stories, experiments, research and backlog of `docs/`: history;
- `.ai/knowledge/`: a description of the code. Only a contract or a decision of the user stated
  there is a requirement; a description the code has outgrown is one line of the report
  ("outdated description"), not a question.

## What Counts

- **Conflict**: there is a concrete situation in which following one requirement breaks the
  other.
- **Unnamed exception**: a special rule departs from a general one, neither of the two nor any
  other source says so, and a reader of the general one alone would do wrong. An exception
  named anywhere, on either side, is not a finding: general rules of `ux.md` are defaults
  ("Keeping This File" there).
- **Drifted copies**: the same requirement stands in two places and their readers would act
  differently. A copy that only says more is not drifted.
- **Requirement against tests or code** (scope 2 only): they disagree. Assume neither that the
  code is right nor that the requirement is: either may be the outdated one.

Not findings: two rules on one subject that can both be followed, a difference of wording, a
rule you would have written otherwise, a gap where nothing is required.

## Before Reporting a Finding

Try to refute it: most apparent contradictions are exceptions written down somewhere else.

- Read both entries whole, with the scope of their files.
- Search all the sources for the subject of the pair, for an exception that settles it.
- Describe the situation in which both can't be followed. If you can't, drop the finding.

## Which Side Is Later

The date of a decision, in this order: the one in the text itself ("user, 2026-12-17"), then
the commit that brought the phrase in (`git log -S'<phrase>' -- <file>`). `git blame` gives the
last edit of the line, a reflow or a move included: a hint, not a date. When it stays unclear,
say so.

## Report

Quotes as they are written. Two parts, in each the costliest to get wrong first:

1. **Needs a decision**: both sides are alive, or nothing shows which one won.
2. **Looks outdated**: a later decision or the code shows which side won, and only the text of
   the other is behind. Propose the new text in a line.

For each finding: its kind, and **confirmed** or **suspected** (what would settle it); both
sides, `file:line` and a short quote each; the situation in which they collide; which side is
later, and the reason if the history gives one. For a decision, also what is asked in plain
words, with an example from the app or the code, understandable without opening the files, and
the answer that looks likelier: the decision is the user's.

End with what was read and what was not. Nothing found is a valid result: don't fill the list,
and don't call it a proof that there are no contradictions.

## After the Report

The user's answer is written into the rules at once: the losing text is changed or removed, an
exception is named at the general rule. Otherwise the next run finds the same again.
