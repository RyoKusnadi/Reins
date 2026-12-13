# Reins

An AI workshop: any AI tool works here by the same loop. The rulebook is [AGENTS.md](AGENTS.md).

![Without a harness the AI guesses and forgets; with Reins it looks first, proves it and saves the lesson](docs/images/why.svg)

- [How it works](#how-it-works)
- [1–3 · Ask, research, plan](#13--ask-research-plan)
- [4–6 · Build, prove, review](#46--build-prove-review)
- [The job board](#the-job-board)
- [7 · Ship](#7--ship)
- [Night runs](#night-runs)
- [Safety](#safety)
- [8 · Learn](#8--learn)
- [The team and the AI tools](#the-team-and-the-ai-tools)
- [The app](#the-app)
- [Stop signs](#stop-signs)
- [Where things go](#where-things-go)
- [What to install](#what-to-install)
- [Check it works](#check-it-works)

## How it works

![The Reins loop: Ask, Research, Plan, Build, Prove, Review, Ship, Learn](docs/images/loop.svg)

| # | Step | Who | What happens |
| --- | --- | --- | --- |
| 1 | Ask | You | One sentence, typed in the app's ask box or sent from your phone. |
| 2 | Research | AI | Reads the project and the web. Writes short notes with sources in `research/`. |
| 3 | Plan | **You** | The AI writes `plans/<job>/plan.md`. You approve it. This is the only manual step. |
| 4 | Build | AI | Small steps, in the job's own copy of the project. |
| 5 | Prove | AI | `checks/run` passes and the real app is tried. |
| 6 | Review | AI | A different AI, one that never wrote the code, checks it against the plan. |
| 7 | Ship | **You** | You merge, for now. |
| 8 | Learn | AI | Every mistake becomes a new rule or check. |

## 1–3 · Ask, research, plan

![From your ask to an approved plan: research, plan, model check, plan review, your yes](docs/images/plan.svg)

- The Captain turns your ask into a plan. No code yet.
- **Done** lists what you would notice, each with a check the AI can run. The checks are written first and must fail before the build starts.
- **Rules** list what must never happen, in any order of steps.
- Jobs with timing, money, or two things at once get a **TLA+ model check**: a computer tries every order of steps. A broken rule comes back as a short bug story, and the plan is fixed before you see it.
- A different AI reviews the plan before you do. A plan is cheaper to fix than code.
- **Needs your yes** lists every always-ask action. Your yes covers exactly those, nothing else.
- After your yes, the "done" checks **lock**. Changing them needs a new yes.
- Tiny jobs, like a typo, skip research and the plan.

## 4–6 · Build, prove, review

![Build, prove and review: job copy, small steps, checks, comment sweep, free checks, AI review sized by risk](docs/images/build.svg)

- Every job gets its own copy (a git worktree in `.reins/jobs/<job>/`) and its own branch. The main copy is never edited directly.
- After each edit: format, lint, tests, and the TLA+ check for jobs that have a model.
- The comment sweep deletes comments before review. Code that needed one is renamed or reshaped.
- Free checks run before any AI looks: all tests, then a secret scan.
- The Reviewer reads the plan and the change, never the Builder's chat. It runs read-only, in a sandbox.
- A finding blocks only if it comes with a proof: a test that fails on the change and passes on the code before it.
- Small bugs are planted in finished code on purpose. The tests must catch them.

## The job board

![The job board: inbox, ready, claimed, building, checking, review, verified, merge queue, done, with parked and paused on the side](docs/images/board.svg)

- The board, the health watch, the merge queue and the timers are plain code. AI is used only for thinking work.
- Claiming a job is one step that can't be split, so no job ever gets two owners. A TLA+ model proves it.
- Each plan lists the areas it will touch. Two jobs that share files never run at the same time.

## 7 · Ship

![Merge speeds: every risk level starts at speed 1; 20 clean merges in a row move low or medium risk to speed 2; one undo moves it back](docs/images/merge.svg)

- Every risk level starts at speed 1: each job stops at Verified and waits for your merge.
- Fixed rules set the lowest risk. Payments, logins, database changes and add-ons are always High. The AI can raise a risk, never lower it.
- Risk is rated again from the finished change. A "low" job that touched login code becomes High.
- After a release, a watch compares errors with just before it. A jump undoes the merge and parks the job.

## Night runs

![A day with Reins: evening start, night jobs, morning brief, day; and what happens at the AI's usage limit](docs/images/night.svg)

- The morning brief lists exactly what needs you, with a short video when `ffmpeg` is installed.
- A weekly recap shows what shipped, what was learned and what is stuck, with a link on every line.
- When a job waits for you, your phone gets one alert with the job name and state only, never plan text or code.
- A chat message from your phone only makes a draft job. Plans and merges are approved in the desktop app.

## Safety

![Safety layers: tripwire, sandbox, secret scan, reviewer, merge queue; outside words are data; keys stay in the keychain; Rule of Two](docs/images/safety.svg)

- **Tripwires** (`tripwires/`) check every action before it runs, with one plug per AI tool. Only humans change them.
- They block writing in the main copy, reading secrets (`.env`, keys, `.ssh`, `.aws`), printing the environment, `sudo`, pushing to main and force pushes.
- **Sandbox:** runs with no one watching use the Mac's `sandbox-exec`. A job can write only to its own copy, and reach only the sites on its list.
- **Pins:** every outside skill and MCP server is checked, then pinned in `pins.lock` by exact version and fingerprint. A changed one won't start.
- No wall is perfect. Each layer assumes the one before it failed.

## 8 · Learn

![The safety ladder: a mistake seen twice moves up from a written rule to a tripwire, a test, a lint rule, and finally a design that makes it impossible](docs/images/learn.svg)

- Error messages say how to fix the problem, so the AI can fix it alone.
- Before a pause, or when the AI's memory fills up, it saves `progress.md`. A fresh chat finishes the job from that note.
- The Gardener runs on a timer: it refreshes old lessons, grades each area and keeps `AGENTS.md` short.

## The team and the AI tools

![Any AI tool reads AGENTS.md and can fill any role: Captain, Researcher, Builder, Reviewer, Gardener](docs/images/team.svg)

- Any tool can fill any role. The Reviewer is always a different AI from the Builder.
- With two tools installed, one builds and the other reviews. With one, the Reviewer is a fresh read-only chat.
- If one AI hits its limit, another takes over from `plan.md` and `progress.md`, and a third reviews.
- Recipes live in `.agents/skills/`, one folder each. An AI opens one only when the job needs it.

## The app

![The desktop app: screens on top of a Rust core that reads and writes the workshop folder, which the AI tools also write to](docs/images/app.svg)

Start it:

    app/launch

- **Home**: the ask box and stop-sign cards. **Jobs**: the board; each job opens to its loop. **Brief**: the morning brief.
- **Recipes**, **Lessons**, **Checks**, **Rules**: read straight from the folder.
- **Health**, **Usage**, **Settings**, **Projects**: who is working, how much of the AI's limits is left, every setting in plain words.
- **Getting started** sets up the tools, the logins and the first project.
- The folder is the single source of truth. Closing the app loses nothing.
- Every action needs a click from you, in the app's own window. When anything is unclear, the app refuses.

To add Reins to another project:

    .agents/skills/places/reins-init --project <folder>

It shows its changes first, writes only missing files, and waits for your yes before touching anything that exists.

## Stop signs

The AI stops and asks you only for these three:

| # | Stop sign | Example |
| --- | --- | --- |
| 1 | The plan can't work, or needs something it didn't list | A new add-on the plan didn't name |
| 2 | Stuck: three failed rounds on the same problem | The same test fails after three fixes |
| 3 | It can't be undone | Deleting data, going live |

These always need your yes: database changes, new add-ons, logins, passwords, permissions, breaking changes, deleting data, spending money, posting in public, going live, and merging into main.

## Where things go

| Path | What goes there |
| --- | --- |
| `AGENTS.md` | The rulebook. 100 lines or fewer. |
| `CLAUDE.md`, `.cursor/rules/` | Signposts to `AGENTS.md`. |
| `.agents/skills/` | Recipes, one folder each. |
| `plans/<job>/` | The plan you approve, and progress notes. |
| `research/` | Research notes, with sources. |
| `reviews/` | Review reports. |
| `checks/` | Checks that prove things work. `checks/run` runs them all. |
| `tripwires/` | Safety scripts, one plug per AI tool. Humans only. |
| `memory/` | Lessons learned and a diary of decisions. |
| `pins.lock` | Every outside skill and MCP server, pinned. |
| `core/` | The Rust core: board, health watch, runner, merge queue, app server. |
| `app/` | The desktop window and `app/launch`. |
| `.reins/jobs/<job>/` | Each job's own copy of the project. |
| `videos/` | Private demo clips. Never in git. |

## What to install

On a Mac, with [Homebrew](https://brew.sh):

| What | Why | How |
| --- | --- | --- |
| Git 2.31 or later | job copies, and the tripwires find the main copy through git | comes with the Xcode Command Line Tools |
| Xcode Command Line Tools | `swiftc` builds the app's window | `xcode-select --install` |
| Python 3.9 or later | tripwires, checks, skills | `brew install python` |
| Rust (`cargo`) | builds the core and the app | `brew install rust` |
| Java 25 | runs the TLA+ checker | `brew install openjdk@25` |
| TLA+ checker (`tla2tools.jar`) | the `formal-check` skill | see below |
| gitleaks 8 | the secret scan before any AI review | `brew install gitleaks` |
| Claude Code (`claude`) | builds; reviews when Antigravity isn't there | `curl -fsSL https://claude.ai/install.sh \| bash` |
| Antigravity CLI (`agy`) 1.5 or later | reviews what Claude Code builds | Antigravity's installer; `agy --version` must work |

Perl and `sandbox-exec` come with macOS. The Reviewer and every proof run inside `sandbox-exec`.

With `agy` on the path, Antigravity reviews. Without it, a fresh read-only `claude` chat does.

Java 25 is keg-only, so it doesn't replace any other Java on the Mac. Reins finds it at `/opt/homebrew/opt/openjdk@25/bin/java`.

The TLA+ checker goes in `~/.reins/tools/`:

    mkdir -p ~/.reins/tools
    curl -fL -o ~/.reins/tools/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar
    shasum -a 256 ~/.reins/tools/tla2tools.jar

The checksum must match `.agents/skills/formal-check/tla2tools.sha256`. That release is rebuilt from every commit, so a later download can differ. If it does, a human checks the new build, then updates the pin.

`REINS_JAVA` and `REINS_TLA_JAR` point to Java and the checker if they're installed somewhere else.

## Check it works

    checks/run

It prints `all N checks pass`, or one line for each failing check.
