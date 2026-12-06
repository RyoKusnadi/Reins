# Step 5: Gates + memory (research)

Checked 2026-12-06 on this Mac against `harness-map/index.html`, `AGENTS.md`, `memory/lessons.md`, `tripwires/guard.py`, and the `reins-mvp` worktree.

## Existing workshop baseline & guard gaps to close

- `tripwires/guard.py` blocks writing to the main copy outside `NOTES` (`plans`, `research`, `reviews`, `memory`, `harness-map`), writing or deleting outside the active job copy, reading secrets (`tripwires/secrets.txt`), `env`/`printenv`, `sudo`, pushing to `main`, force pushes, and editing `PROTECTED` (`tripwires`, `.claude/settings.json`, `.agents/hooks.json`, `.codex`, `.cursor/hooks.json`, `.github/hooks`, `.opencode/plugins`) unless `REINS_HANDS_ON=1`.
- Because `.reins/` in the main copy is not in `NOTES`, files under `.reins/locks/<job>.json` and `.reins/state/<job>.json` are already write- and delete-protected from AI tools when `REINS_HANDS_ON` is unset, following `memory/lessons.md` ("never let text the AI wrote decide the AI's own limits").
- Three bypasses in `tripwires/guard.py` must be closed for Step 5 lock/always-ask enforcement:
  1. `check_change()` (`tripwires/guard.py:198`) returns early for `ctx.owner == job` or `ctx.owner is None and verb == "writing"`, so lock/always-ask checks for `job_root(path)` must run before that early return.
  2. `check_code()` (`tripwires/guard.py:582`) only resolves string literals starting with `/`, `~`, or `..`; relative literals (e.g., `open('checks/done.sh','w')`) must also resolve against `ctx.cwd` when checking locks and always-ask paths.
  3. `check_git_in_job()` (`git apply`, `git reset`, `git cherry-pick`, `git revert`, `git stash pop/apply`) only checks `PROTECTED` today and must also check locked `## Done` paths and always-ask paths.
- `checks/tripwires-locked.sh` requires `tripwires/` and all 6 tool hook configs in any job copy to match the main copy byte-for-byte. `checks/review-size.sh` parses `PROTECTED` from `tripwires/guard.py` and checks every entry is `High` risk in `.agents/skills/reviewer/review-size`.
- Installed tools on this Mac: `git`, `python3`, `java`, `gitleaks`, `agy`, `jq`, `node`, and `/Applications/Google Chrome.app`. Not installed: `claude`, `shellcheck`, `ruff`, `shfmt`, `prettier`, `cargo`, `rustc`. Step 5 gates must work with zero new add-ons, using external formatters/linters or headless Chrome opportunistically with deterministic fallbacks.

## After-edit hook schemas across all 6 AI tools

- **Claude Code** (`.claude/settings.json`): `hooks.PostToolUse` with `"matcher": "Edit|Write|MultiEdit|NotebookEdit"`, receiving JSON over `stdin` (`tool_input.file_path`, `cwd`). Rewriting files silently during `PostToolUse` triggers extra external-change reminders in the context window, so after-edit hooks check and report <=5 concise fix lines instead of mutating files.
- **Antigravity** (`.agents/hooks.json`): `PostToolUse` matcher-wrapped array (`"matcher": "write_file|edit_file|write_to_file|replace_file_content|multi_replace_file_content"`), JSON over `stdin` (`toolCall.args.Path`/`AbsolutePath`/`TargetFile`, `workspacePaths`).
- **Cursor** (`.cursor/hooks.json`): `hooks.afterFileEdit` receives edited file details over `stdin`.
- **OpenAI Codex** (`.codex/hooks.json`): `hooks.PostToolUse` with `"matcher": "apply_patch|Edit|Write"`, JSON over `stdin`.
- **GitHub Copilot** (`.github/hooks/reins.json`): `hooks.postToolUse` command hook.
- **OpenCode** (`.opencode/plugins/reins.js`): `"tool.execute.after"` receives `input.tool` and `input.callID`, while `output.args` is populated in `"tool.execute.before"` — so the plugin caches `{ tool, args }` by `callID` in `tool.execute.before` and forwards it in `tool.execute.after`.
- All 6 call `tripwires/connectors/after_edit.py`, which resolves the target `.agents/skills/gates/after-edit` from `job_root(edited_path)` / `job_root(cwd)` before falling back to `MAIN`, and exits 0 cleanly if `after-edit` does not exist yet (e.g., on `main` before merge or in throwaway `tripwires/test.py` repos).

## Budget dial and CLI effort/model flags

- Verified locally via `agy --help`: `agy` supports `--effort (low|medium|high|xhigh|max)`, `--model`, `--print-timeout`, and `--output-format (text|json|stream-json)`.
- Claude Code CLI (`claude -p`) supports `--effort (low|medium|high|xhigh|max)`, `--model` (e.g., `sonnet`, `opus`, `haiku`), and `--max-budget-usd`.
- `.agents/skills/reviewer/review` invokes `agy` or `claude`, and `checks/helpers/review-demo.sh` reads the prompt from the last argument (`"${*: -1}"`), so placing `--effort` and `--model` flags before `-p` / `--` stays backwards-compatible. To avoid passing Claude-only model names to `agy`, `gates/budget` resolves tool-specific models (omitting `--model` for `agy` standard unless `REINS_MODEL_STANDARD_AGY` is set, using `REINS_MODEL_TOP_AGY` when set on escalation, and `sonnet`/`opus` for `claude` unless overridden via `REINS_MODEL_*_CLAUDE`).

## Past session transcript logs

- Antigravity CLI stores transcripts at `~/.gemini/antigravity-cli/brain/<conversation-id>/.system_generated/logs/transcript.jsonl` (`transcript_full.jsonl` for truncated fields).
- Claude Code stores transcripts at `~/.claude/projects/<encoded-project-path>/<session-uuid>.jsonl` (`type`: `user`/`assistant`/`system`, `timestamp`, `message.content`).
- `.agents/skills/memory/ask-session` reads both formats (and explicit `.jsonl` paths for tests), redacts patterns from `tripwires/secrets.txt`, and caps output lines.

## Comment sweep compatibility with Step 4 checks

- `checks/helpers/review-demo.sh`, `checks/review-size.sh`, `checks/free-checks.sh`, and `checks/review-runner.sh` do not add new code comments in their pass-path runs (`// app` and `// login` live in the `main` base commit).
- Invoking `"$here/../gates/comment-sweep"` inside `reviewer/free-checks` *after* `gitleaks` on added lines in `base..head` keeps Step 4's `// gitleaks:allow` test and temp-repo tests intact, and passing `REINS_BASE` to the Step 4 tip commit prevents pre-Step-5 comments from blocking Step 5's own review.

## Sources

- `AGENTS.md`, `harness-map/index.html`, `memory/lessons.md`
- `tripwires/guard.py`, `tripwires/secrets.txt`, `tripwires/connectors/antigravity.py`, `tripwires/connectors/claude_code.py`, `.opencode/plugins/reins.js`
- `checks/tripwires-locked.sh`, `checks/review-size.sh`, `checks/free-checks.sh`, `checks/helpers/review-demo.sh`
- `.agents/skills/reviewer/review`, `.agents/skills/reviewer/free-checks`, `.agents/skills/reviewer/review-size`
- https://code.claude.com/docs/en/hooks
- https://code.claude.com/docs/en/cli-reference
- https://antigravity.google/docs/cli/hooks
- https://antigravity.google/docs/cli/headless
