# Decisions

One line per architectural or workflow decision. Comments in code can reference `#<id>` from this table.

| ID | Date | Job | What | Why | Proof |
| --- | --- | --- | --- | --- | --- |
| `atomic-claim` | 2026-12-05 | practice-job-board | Hard-link finished file into place | Single atomic step prevents two owners | `checks/formal-check.sh` |
| `step5-locks-outside-notes` | 2026-12-06 | reins-mvp-step5 | Store locks and job counters in `.reins/` | AI tools cannot edit or reset their own caps | `checks/done-lock.sh`, `checks/stop-signs.sh` |
| `comment-sweep-offset-splice` | 2026-12-07 | reins-mvp-step5 | Splice disallowed comments by exact character offset and re-parse before writing | Prevents line deletion from corrupting surrounding code on multi-line comments | checks/comment-sweep.sh |
| `stop-check-fail-closed` | 2026-12-07 | reins-mvp-step5 | Fail closed in stop-check on missing lock/state or non-active status and update progress via update-status | Preserves resume instructions while enforcing all 3 stop signs automatically | checks/stop-signs.sh |
| `harness-authoritative-pin` | 2026-12-07 | reins-mvp-step5 | Take max min_score and union of cases across runner, main, and job lock | Prevents a branch under review from lowering its own harness pass bar | checks/harness-eval.sh |
