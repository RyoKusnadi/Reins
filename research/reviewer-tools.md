# Tools for the Researcher and Reviewer (step 4)

Checked 2026-12-05 on this Mac.

## Antigravity CLI (`agy` 1.5.25, at `~/.local/bin/agy`)

- `agy --mode plan -p "<prompt>"` runs one prompt with no one watching and prints the answer. Flags must come **before** `-p`: `agy -p --mode plan ...` fails with exit 2 ("-p took --mode as its prompt").
- Tried: asked in plan mode to create a file. It wrote nothing in the folder (only its own plan under `~/.gemini/antigravity-cli/brain/`) and exited 0. Output reached a file through a redirect, so the non-TTY stdout bug in issue #76 doesn't hit 1.5.25.
- Plan mode uses read-only search and viewing tools. In print mode, tools that need approval are denied unless an allow rule exists. So the Reviewer **can't run tests**. A proof of a bug has to be a command that our own script runs.
- `--sandbox` restricts the terminal. `--print-timeout` caps a run. Login comes from an earlier interactive session.
- Sources: https://antigravity.google/docs/cli/headless, https://antigravity.google/docs/cli/modes, https://github.com/google-antigravity/antigravity-cli/issues/76

- Tried inside `sandbox-exec` with the project write-denied: it runs. Headless, it refuses `read_file` ("a tool required the read_file permission that headless mode cannot prompt for"). Fix without touching saved settings: `--settings '{"permissions":{"allow":["read_file","list_dir","grep_search","find_by_name"]}}'` (this session only, never saved). `--add-dir <dir>` lets it read outside the project. With both, it read an outside file, found a planted bug, and wrote nothing in the project. About 30 s.

## Fresh read-only chat (one-tool fallback)

- `claude -p --permission-mode plan "<prompt>"`: Claude Code in plan mode doesn't edit files. It's a new chat, so it never sees the Builder's chat.
- Tried inside `sandbox-exec`: works, about 10 s. With `--add-dir <dir>`, the prompt must come after `--`, or it's read as another dir.

## gitleaks (secret scan), not installed

- `brew install gitleaks`. Since v8.19, `gitleaks git` scans a repo's history and `gitleaks dir <path>` scans files. They replaced `detect` and `protect`.
- Exit 1 means leaks found, but also errors. `--exit-code 2` separates "found leaks" from "broke".
- Sources: https://github.com/gitleaks/gitleaks, https://awslabs.github.io/automated-security-helper/main/docs/plugins/builtin/gitleaks/

## Lint

- Nothing extra is installed (no shellcheck, no ruff). `checks/scripts-parse.sh` already runs `bash -n` and `python3 -m py_compile`. That is the lint for now. A real linter is a new add-on.

## Break it on purpose (mutation testing)

- Standard tools (mutmut, cargo-mutants, Stryker) are language-specific add-ons. A small mutator that only flips operators on the **changed lines** (`==`/`!=`, `<`/`<=`, `&&`/`||`, `True`/`False`, `exit 0`/`exit 1`) and reruns the job's tests needs no add-on. Every mutant must make a test fail.

## What this means for the plan

- The Reviewer's report lists findings. A **blocking** finding must carry a proof command. Our script runs it on the change: it must fail there. Findings without a failing proof become notes, so a made-up bug can't block.
- Review size and skip rules are plain code over the diff, so `checks/run` can test them without AI.
- Whether the AI Reviewer really finds a planted bug costs AI usage, so it's an eval run by hand, not part of `checks/run`.
