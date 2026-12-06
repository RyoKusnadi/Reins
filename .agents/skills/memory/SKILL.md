---
name: memory
description: Records lessons (escalating repeats up the safety ladder), tracks decisions in memory/decisions.md, writes and checks resume handoffs in plans/<job>/progress.md, and queries past session transcripts.
---

# Memory

Keeps lessons, architectural decisions, resume notes, and past-session lookups short and structured.

## Tools

- **Record a lesson (`record-lesson`):**
  - `.agents/skills/memory/record-lesson --tag <tag> --job <job> --text "<lesson>"`
  - Appends to `memory/lessons.md`. On a 2nd+ occurrence of the same tag, prints `[ESCALATE]` with the ladder: `written rule -> tripwire -> test -> lint -> impossible by design`.
  - Parked and stopped jobs record lessons here too, not only shipped jobs.
- **Record a decision (`record-decision`):**
  - `.agents/skills/memory/record-decision --id <id> --job <job> --what "<what>" --why "<why>" --proof "<proof>"`
  - Appends a structured row to `memory/decisions.md` so code comments can link `#<id>` without repeating prose.
- **Pause & resume handoff (`handoff`):**
  - Before pausing or when context reaches 40–60%: finish the current step, save, and run:
    `.agents/skills/memory/handoff write --job <job> --status paused --completed "..." --next "..." --resume-cmd "..."`
  - Fresh sessions validate `plans/<job>/progress.md` and check against locked plan drift with:
    `.agents/skills/memory/handoff check --job <job>`
  - Small plan notes found while building go in `progress.md`. Changing `## Done`, `## Rules that always hold`, or `## Risk` requires a new human yes.
- **Query a past session (`ask-session`):**
  - `.agents/skills/memory/ask-session --query "<keyword>" [--file <path.jsonl>] [--limit 8]`
  - Searches Antigravity and Claude Code JSONL logs read-only with secret redaction.
