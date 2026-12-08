# Secrets Skill (Step 8a)

Plain-code tools for key isolation, canary leak detection, and three-gate secret scanning.

- `secrets`:
  - `secrets has <name> [--service reins] [--keychain PATH]` checks OS keychain presence without printing any secret.
  - `secrets run --name <name> --env <VAR> [--service reins] [--keychain PATH] -- <cmd...>` injects one key into a single subprocess env, scrubs leaked values from stdout/stderr, and forgets the key on exit.
- `secret-scan`:
  - `--staged` (Gate 1 pre-commit, `--diff-filter=d` allows `git rm .env` while banning `.env`/secret additions and canary/key leaks)
  - `--repo DIR [--history] [--notes]` (Gate 2 `checks/run`, scanning tracked files, git history, `plans/`, `research/`, `reviews/`, `memory/`, `.reins/runtime/`, `.reins/state/`)
  - `--diff BASE HEAD` (Gate 3 `merge_queue.rs` pre-merge verification)
  - `--text-stdin` (pre-write scan for `morning-brief` and `autopilot/run-job`)
- `pre-commit`: template hook invoking `secret-scan --staged`.
