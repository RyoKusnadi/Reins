---
name: autopilot
description: Run one human-approved locked Reins job unattended at Speed 1 through sandboxed Build, Prove, and Fresh-eyes Review, stopping at verified for human merge.
---

# Autopilot (Speed 1)

Takes one locked, human-approved plan from Build -> Prove -> Fresh-eyes Review inside an isolated job copy and stops at `verified` waiting for human merge. Never merges into `main`.

## Tools

- **Run one job (`run-job`):**
  - `.agents/skills/autopilot/run-job [--repo <main>] [--tool claude|agy] [--dial small|medium|large] <job>`
  - Refuses to start unless `gates/lock-job --verify` passes and `.reins/jobs/<job>` exists on a non-`main` branch.
  - Checks `gates/stop-check` before every round, writes `.reins/runtime/<job>/heartbeat.json` at every stage, runs the Builder inside `builder.sb`, updates `gates/job-state round --tokens`, verifies clean git + `checks/run` + `reviewer/review`, checks `always-ask` diffs via `tripwires/locks.py`, sets `job-state verified`, and writes `plans/<job>/report.md`.
- **Builder sandbox (`sandbox`, `builder.sb`):**
  - `.agents/skills/autopilot/sandbox <job> <job-dir> <main-dir> <command...>`
  - Uses macOS `sandbox-exec` with `(deny file-write*)` and an explicit allow-list for the job copy, worktree git refs/objects, external `$TMPDIR`, and tool state directories, blocking `MAIN`, `.reins/locks/`, `.reins/state/`, `tripwires/`, hook configs, `refs/heads/main`, and secrets.
- **Live demo (`eval`):**
  - `.agents/skills/autopilot/eval` runs one small locked demo job in a throwaway repo with real `claude` Builder + real `agy` Reviewer at Speed 1.
