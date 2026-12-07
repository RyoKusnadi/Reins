---
name: gates
description: Enforces plan locks, after-edit checks, isolated per-job app runs, comment sweeping, budget dial tiers, and the 3 stop signs with round/time/token caps.
---

# Gates

Automated checks and hard stops that run around every build step.

## Tools

- **Lock a plan after human approval (`lock-job`):**
  - Lock (human only, `REINS_HANDS_ON=1`): `.agents/skills/gates/lock-job --job <job> plans/<job>/plan.md`
  - Verify (read-only): `.agents/skills/gates/lock-job --job <job> --verify plans/<job>/plan.md`
  - Unlock (human only, `REINS_HANDS_ON=1`): `.agents/skills/gates/lock-job --job <job> --unlock plans/<job>/plan.md`
  - Only explicit `- [allow: <category>]` lines in `## Needs your yes` (or `--allow`) grant always-ask approvals.
- **After-edit checks (`after-edit <file>`):**
  - Runs syntax, read-only formatting checks, targeted `checks/<name>.sh`, `checks/harness/run` (on `AGENTS.md`, `.agents/skills/**`, `memory/lessons.md`), and `formal-check/run` (on `.tla`/`.cfg`).
  - Prints <=5 concise lines with a `Fix:` hint on failure; writes full output to `.reins/logs/after-edit.log`.
- **Isolated job runtime (`job-env`):**
  - `job-env port <job>`, `job-env start <job> --cmd "..." [--cwd ...]`, `job-env status <job>`, `job-env logs <job>`, `job-env screenshot <job>`, `job-env stop <job>`.
  - Stores PIDs, logs, and screenshots solely in `.reins/runtime/<job>/`, leaving the job copy clean.
- **Comment sweep (`comment-sweep`):**
  - `comment-sweep --check <file>...` or `--apply <file>...` or `--check --diff <base> <head> --repo <dir>`.
  - Deletes plain/workaround/rule-guard comments and lint suppressions (`# noqa`, `# type: ignore`, `// eslint-disable`, `// @ts-ignore`, `#[allow(...)]`, `# shellcheck disable=`), flags code to reshape, and keeps only: license headers, cited external quirks, public API docstrings, issue links, and `Why:` pointers to `memory/decisions.md`.
- **Budget dial (`budget`):**
  - `budget --dial <small|medium|large> --role <captain|researcher|builder|reviewer|checks> --failures <n> --tool <agy|claude> --format <json|flags|shell>`.
  - Checks and reviews run one effort level lower; top model unlocks only at `failures >= 2`.
- **Stop signs & caps (`job-state`, `stop-check`):**
  - Monotonic counters in `.reins/state/<job>.json` (`init`, `round`, `restart`, `status`, `park`, `stop`, `verified`, `done`, `reset`). Restarts count toward the round cap. `verified` only transitions from `active` and marks Speed 1 completion waiting for human merge.
  - `stop-check <job>` checks Stop 1 (plan drift / unlisted always-ask), Stop 2 (round, time, token caps), and Stop 3 (irreversible actions).
