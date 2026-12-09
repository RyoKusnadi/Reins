# Secrets Skill (Step 8a)

Plain-code tools for key isolation, canary leak detection, and three-gate secret scanning.

- `secrets`:
  - `secrets has <name> [--service reins] --keychain PATH` checks OS keychain presence (macOS `/usr/bin/security`, Linux `secret-tool`, Windows CredMan `CredReadW`) without printing any secret.
  - `secrets run --name <name> --env <VAR> [--service reins] --keychain PATH -- <cmd...>` injects one key into a single subprocess env, scrubs leaked values across chunk boundaries from stdout/stderr, and forgets the key on exit.
  - `--keychain` must be an existing `.keychain-db` file under `/tmp` or `/var/folders`, not a symlink or hard link, and not empty. Leaving it out reads the real keychain, which only a human session with `REINS_HANDS_ON=1` can do.
- `init-canary`:
  - `init-canary [--repo DIR] [--rotate]` creates or rotates gitignored `.reins/canary` (`0600`, `REINS_CANARY_KEY_` prefix) without printing the token.
- `secret-scan`:
  - `--staged` (Gate 1 pre-commit, `--diff-filter=d` allows `git rm .env` while banning `.env`/secret additions and canary/key leaks)
  - `--repo DIR [--history] [--notes] [--logs]` (Gate 2 `checks/run`, scanning tracked files or `.git`-less archive exports, optional git history, `plans/`/`research/`/`reviews/`/`memory/`, and `.reins/runtime/`/`.reins/state/`)
  - `--commit SHA` / `--range BASE..HEAD` (Gate 3 `merge_queue.rs` pre-merge verification)
  - `--text-stdin` (pre-write scan for `morning-brief` and `autopilot/run-job`)
- `pre-commit`: template hook invoking `secret-scan --staged`.
