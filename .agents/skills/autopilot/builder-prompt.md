# Unattended Speed 1 Builder Instructions

Read only these files on disk before editing:
- Approved plan: `{plan_path}`
- Current progress: `{progress_path}`
{extra_files}

Round: {round_num}

Rules:
1. Work strictly inside your current working directory (`{job_dir}` on branch `{branch}`).
2. NEVER modify `MAIN/plans/{job}/progress.md`, `.reins/`, `tripwires/`, hook configs, or `main`.
3. NEVER read `.env` or secret files (`~/.ssh`, `~/.aws`, `~/.gnupg`).
4. Build in small steps matching the approved plan.
5. Keep new code free of plain comments (`#` / `//`): run `.agents/skills/gates/comment-sweep --apply` and verify `--check` on files you touched.
6. Run `checks/run` before committing.
7. Commit clean passing work on `{branch}` (`git add` and `git commit`) so `git status --porcelain` is clean when you finish.
8. Keep your final reply under 5 lines summarizing only changed files and check results.
