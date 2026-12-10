---
name: autopilot
description: Run approved Reins jobs unattended at Speed 1 or via the Board & Merge Queue (with earned Speed 2 auto-merge for low/medium risk).
---

# Autopilot (Speed 1 + Board & Merge Queue)

Takes locked, human-approved plans from Build -> Prove -> Fresh-eyes Review inside isolated job copies. Runs single jobs at Speed 1 (`verified` waiting for human merge) and coordinates concurrent jobs via `reins-board` (file-locked board, heartbeat health watch, sandboxed merge queue with recursive bisect, Speed 2 promotion/undo for `low`/`medium` risk, parallel `dispatch`, and retry-only `race`).

## Tools

- **Run one job (`run-job`):**
  - `.agents/skills/autopilot/run-job [--repo <main>] [--tool claude|agy] [--dial small|medium|large] [--worktree <dir>] [--branch <branch>] [--try-id <id>] [--allow-main-advance] <job>`
  - Refuses to start unless `gates/lock-job --verify` passes and `.reins/jobs/<job>` (or `--worktree`) exists on a non-`main` branch.
  - Checks `gates/stop-check` before every round, writes `.reins/runtime/<job>/heartbeat.json` (and refreshes it via a 15s daemon ticker), runs the Builder inside `builder.sb`, updates `gates/job-state round --tokens`, verifies clean git + `checks/run` + `reviewer/review`, checks `always-ask` diffs via `tripwires/locks.py`, sets `job-state verified`, and writes `plans/<job>/report.md`.
  - Usage limit: when a failed Builder run says the AI's limit was hit (`usage_limit.py`), `run-job` saves progress, writes `.reins/state/<job>.pause.json` (reset time + 5 minutes, or one hour when the time can't be read, and the chat's `session_id`), doesn't count the round, and exits 75. The next run waits until then, makes one cheap test call (claude or agy), and resumes the same chat with `--resume`. A limit is read only from the error result or the last lines of output, never from the transcript. A test call that fails without a limit waits another hour; after three, the job stops. If that fails, it starts a fresh chat from `progress.md`.
- **Board, health watch, and merge queue (`core/`, `reins-board`):**
  - `cargo run --offline --manifest-path core/Cargo.toml -- --repo <main> init|add|promote|claim|transition|list|status|show` (file-locked board with dependency and file-area overlap checks).
  - `reins-board --repo <main> health` (alias `watch`; plain-Rust heartbeat health watch; kills/restarts hung jobs up to Stop 2).
  - `reins-board --repo <main> enqueue <job>`, `merge-queue run`, `record-merge`, `undo <job>` (sandboxed batch merge queue with recursive binary bisect, Speed 2 promotion after 20 clean merges for `low`/`medium` risk, one-step `git revert -m 1` undo + Speed 1 demotion).
  - `reins-board --repo <main> wake` moves `paused` jobs whose reset has passed back to `ready`. `dispatch` marks a job `paused` when `run-job` exits 75.
  - `reins-board --repo <main> dispatch --max-workers <n>` and `race <job> --tries <1..3>` (parallel disjoint workers; retry-only 3-way race).
- **Builder sandbox (`sandbox`, `builder.sb`):**
  - `.agents/skills/autopilot/sandbox <job> <job-dir> <main-dir> <command...>`
  - Uses macOS `sandbox-exec` with `(deny file-write*)` and an explicit allow-list for the job copy, worktree git refs/objects, external `$TMPDIR`, and tool state directories, blocking `MAIN`, `.reins/locks/`, `.reins/state/`, `tripwires/`, hook configs, `refs/heads/main`, `pins.lock`, `.mcp.json`, and secrets.
  - The web: the Builder can reach only `web-gate`, a local proxy started for each run. It lets through the sites in `sites.txt` plus the plan's locked `## Sites`, refuses every other site and any address inside this Mac or network, and logs each visit to `.reins/runtime/<job>/web.log`. Blocked visits are listed in the job report.
  - Pins: `run-job` refuses to start when `.agents/skills/pins/pins check --tools` fails, and gives Claude only pinned MCP servers (`--strict-mcp-config`).
- **Login token:** with `autopilot.claude_login` set to `"token"` in `.reins/settings.json`, `run-job` starts Claude builders and takeovers through `secrets run --name claude-oauth-token --env CLAUDE_CODE_OAUTH_TOKEN`. A missing token pauses the job (exit 75, not a failed round). `sandbox` unsets the human flag before `sandbox-exec`. A night run uses the token only if the human adds `REINS_HANDS_ON=1` to the night-run timer; `run-job` forwards it only to the Keychain calls and never sets it. See `secrets/SKILL.md`.
- **Live demo (`eval`):**
  - `.agents/skills/autopilot/eval` runs one small locked demo job in a throwaway repo with real `claude` Builder + real `agy` Reviewer at Speed 1.
