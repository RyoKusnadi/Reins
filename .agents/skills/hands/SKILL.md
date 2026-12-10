---
name: hands
description: Let a second AI take over at a usage limit, and a second person approve through GitHub pull requests.
---

# More hands

All settings live in `.reins/settings.json`. Nothing here runs until a human sets it.

## Takeover

- Setting: `hands.takeover` = `{"on": true, "tool": "agy", "max_tokens": 100000, "max_turns": 20}`. Off by default.
- It happens only when the builder hits its usage limit, `tool` names the other tool, and that tool's tripwire plug is switched on (`.claude/settings.json` or `.agents/hooks.json` runs its connector).
- Reins writes a "Takeover handoff" section into `plans/<job>/progress.md`. The other tool starts fresh from AGENTS.md, plan.md and progress.md. It never resumes the first tool's chat, login or session.
- It runs one round, under its own caps. `max_turns` is passed to claude. agy has no turn-cap flag, so its round relies on `max_tokens` plus the print timeout. A round over `max_tokens`, or one that reports no token count, stops the job (stop sign 2). After it, the first tool pauses at its limit as usual.
- Any other case pauses the job until the limit resets.
- The job's state lists every tool that built it: `builders`.
- `reviewer/review` refuses a tool in `builders` and names the tool to use instead. Try runs record builders too. A state file that can't be read means refuse; a missing one only warns, so human-built branches can be reviewed.

## GitHub (`github-pr`)

- Setting: `hands.github` = `{"on": true, "command": ["gh"], "base": "main", "remote": "origin", "asker": "login"}`. Off by default; every subcommand but `ruleset` does nothing while it is off.
- `open --job J [--asker LOGIN]`: one draft PR for `job/J`, after pushing `job/J` itself (never main, never forced). run-job calls it when a job has commits, and the asker is `hands.github.asker` or the ask record's author. The number is kept in the job's state as `pr_number`.
- `ready --job J`: marks the PR ready once the job is verified. run-job calls it.
- `approve --job J --commit H`: `gh pr review --approve` under your own `gh` login. Refuses when the PR head isn't H. The app runs it from the "Approve On GitHub" button on the job page, only when GitHub is on and the job is checked. Plan approval never calls it.
- `ruleset`: prints a ruleset JSON (approval of the latest push, no bypass for the bot). It never applies it; you do.
- `approved --job J --risk R --commit H`: used by the merge queue. Exit 0 to go, 3 to wait.

## Approvers

`.reins/approvers.json`: `{"bot": "reins-bot", "low": ["alice"], "medium": ["alice"], "high": ["alice", "bob"]}`.

With GitHub on and a list for the job's risk, the merge queue waits until the PR has an APPROVED review of the latest push, which must be the job's merged commit, by a listed login. The bot and the asker never count. A risk with no list is not held back. With GitHub off, the queue is unchanged.

## Checks

`checks/takeover.sh`, `checks/github-pr.sh`, `checks/review-state.sh`.
