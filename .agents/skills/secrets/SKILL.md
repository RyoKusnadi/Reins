---
name: secrets
description: Keeps keys out of the AI's hands. Checks the OS keychain without printing a key, injects one key into a single command and scrubs leaks from its output, makes the canary token, and scans for secrets in three gates.
---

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

## Builder login token

- A human runs `claude setup-token` and saves the result in the Keychain: service `reins`, account `claude-oauth-token`.
- Set `autopilot.claude_login` to `"token"` in `.reins/settings.json`. `run-job` then starts a Claude builder (and a Claude takeover) through `secrets run --name claude-oauth-token --env CLAUDE_CODE_OAUTH_TOKEN`. The read happens in `run-job`, outside the sandbox.
- Night runs use the token only if the human adds `REINS_HANDS_ON=1` to the night-run timer themselves, as the phone timer does. `run-job` never sets that flag. At start it removes the flag from its own environment, keeps a private note of it, and passes it back only to its `secrets has` and `secrets run` calls. Every other child (builder, reviewer, locked checks, gates, git) never sees it, and the builder, check and reviewer sandboxes also unset it. A token that vanishes between the two calls pauses the job like a missing one. Without the flag the job pauses with the missing-login message. Tests set `REINS_TOKEN_KEYCHAIN=<temp keychain>` instead.
- A missing token pauses the job with "builder login missing: run claude setup-token and save it as claude-oauth-token". The round is not counted.
- `secret-scan` flags `sk-ant-oat01-` values (rule `claude-login-token` in `reviewer/gitleaks.toml`).
