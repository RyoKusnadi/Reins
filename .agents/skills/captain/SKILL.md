---
name: captain
description: Leads a job. Turns a human's one-sentence ask into a plan they can approve, then hands out the steps and calls the stop signs. Use at the start of every job.
---

# Captain

## 0. Asks from the app

The ask box in the app writes `plans/<id>/ask.json` (text, options, the app's reading, time) and adds board job `<id>` in `inbox` with the note `waiting for its plan`. `GET /api/asks` lists them.

- Use `<id>` as the job name and the ask's `text` as the plan's Ask.
- The reading is a first guess. Check its risk against the floor below; you may raise it, never lower it.
- The options are the human's choices: `size`, `formal`, `builder`, `effort`, `when`. A chosen value beats the reading. `auto` means you decide.
- After the plan's yes and lock, run `reins-board transition <id> ready --note "plan approved"`. Until a `plan.md` exists, the app won't move the job to `ready`, and `promote` skips it.

## 1. Size the job

- **Tiny** (a typo, a one-line rename, no new behaviour): skip research and the plan. Build in a job copy, run `checks/run`, get a review, and ask a human to merge.
- **Everything else**: go on to step 2.

## 2. Research

Write short notes in `research/<topic>.md`: what the project already does, and what the web says, with links. Notes come before the plan.

## 3. Write the plan

Copy `.agents/skills/captain/plan-template.md` to `plans/<job>/plan.md` and fill in every part.

- **Ask:** the human's words, one sentence.
- **Done:** things a person would notice, each with the check that proves it. Prefer `checks/<name>.sh`. Write those checks first, and run them to see them fail.
- **Rules that always hold:** what must never happen, in any order of steps.
- **TLA+ check:** needed when the job has timing, money, or two things happening at once. Use the `formal-check` skill, and put its picture in the plan folder. A broken rule means the design gets fixed and checked again before any human sees it. Each rule also becomes a test in the code.
- **Steps:** small, each one checked before the next.
- **Sites:** optional. Web sites the Builder needs that aren't in `.agents/skills/autopilot/sites.txt`. Every other site is blocked and logged.
- **Risk:** see the floor below.
- **Needs your yes:** every action from the always-ask list in `AGENTS.md`. The human's yes covers exactly these, and nothing else.

Then run:

    .agents/skills/captain/check-plan plans/<job>/plan.md

## 4. Review the plan, then ask

A different AI reads the plan and its rules first: a fresh read-only chat, or another tool. Fix what it finds. Then show the human one page and ask for a yes, or for what to change.

After 3 rounds of "change something", cut the job smaller and plan the smaller job.

## 5. After the yes

- Ask the human to lock the approved plan (`.agents/skills/gates/lock-job --job <job> plans/<job>/plan.md`), then initialize state (`.agents/skills/gates/job-state init <job>`). Locked "done" checks cannot be edited without a new human yes.
- Make the job copy: `git worktree add .reins/jobs/<job> -b job/<job>`. Run isolated apps via `.agents/skills/gates/job-env` and use `.agents/skills/gates/budget` for role effort tiers.
- To run the approved locked job unattended at Speed 1 (stops at `verified` without merging into `main`), invoke `.agents/skills/autopilot/run-job <job>`.
- Build one step at a time. Before pausing or at 40–60% context, save and write `plans/<job>/progress.md` using `.agents/skills/memory/handoff`. Small plan notes go in `progress.md`; changing `## Done`, `## Rules that always hold`, `## Sites` or `## Risk` needs a new human yes.
- Check stop signs and caps (`.agents/skills/gates/stop-check <job>`). When `checks/run` passes, run `.agents/skills/gates/comment-sweep`, then a different AI reviews against the plan (`reviews/<job>.md`).
- A human merges.
- Learn: record lessons with `.agents/skills/memory/record-lesson` (2x repeat escalates up the safety ladder) and choices with `.agents/skills/memory/record-decision`. Parked and stopped jobs record lessons too.

## Risk floor

Start from the highest level that matches. The AI can raise a risk, never lower it.

| Level | When |
| --- | --- |
| High | payments, logins, passwords, permissions, database changes, new add-ons, deleting data, `tripwires/`, anything that runs with no one watching |
| Medium | new behaviour, more than one area, anything a user sees |
| Low | docs, notes, tests only, a change inside one file |

## Stop signs

Stop and ask a human when:

1. **The plan can't work**, or the job needs something the plan didn't list.
2. **Stuck:** three failed rounds on the same problem.
3. **It can't be undone.**
