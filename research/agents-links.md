# Paths named in AGENTS.md

Found with `grep -o '`[^`]*`' AGENTS.md` in the `reins-mvp` job copy, 2026-12-05.

- Paths are written in backticks. 14 of them are real paths: `AGENTS.md`, `CLAUDE.md`, `.cursor/rules/`, `.agents/skills/`, `plans/`, `research/`, `reviews/`, `checks/`, `checks/run`, `checks/last.log`, `tripwires/`, `memory/`, `harness-map/`, `harness-map/index.html`.
- Some are patterns, not paths: `plans/<job>/plan.md`, `checks/<name>.sh`, `.reins/jobs/<job>/`. They contain `<`, and the check skips them.
- Some aren't paths: `.env`, `.ssh`, `.aws` (secrets the tripwires block), `sudo`, `REINS_HANDS_ON=1`. A path has a `/` or a file ending such as `.md`, `.sh` or `.html`. The secret names are left out by name.
- `harness-map/` is git-ignored, so it's missing in every job copy. It lives only in the main copy, found from `git rev-parse --git-common-dir`. An ignored path has to exist in the main copy.
- `checks/last.log` is git-ignored too. `checks/run` empties it before any check runs, so it exists whenever the check runs.
- Each check is one `checks/<name>.sh` that exits 0 on pass, with its reason on the last line (AGENTS.md, "Run the checks").

Sources: `AGENTS.md`, `checks/run`, `.gitignore`.
