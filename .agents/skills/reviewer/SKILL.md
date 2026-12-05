---
name: reviewer
description: Checks a finished change against its approved plan, with a different AI than the one that built it. Only proven bugs block. Use when checks/run passes and the builder says a step is done.
---

# Reviewer

The Reviewer reads; it never changes the project. Its eyes stay fresh: it never gets `memory/` or the builder's chat.

## Run a review

From the job copy, with everything committed:

    .agents/skills/reviewer/review <job>        # or a path to plans/<job>/plan.md

It compares the branch with where it left `main` (or `REINS_BASE`), and writes `reviews/<job>.md` in the main copy. One run is one round:

1. **Round count:** after three rounds without a pass it refuses. That's stop sign 2: ask a human.
2. **Free checks** (`free-checks`): `checks/run`, then `gitleaks` on the changed files. A failure ends the round before any AI.
3. **Size** (`review-size`): the risk is the higher of the plan's and the change's. High-risk paths (guards, hooks, checks, logins, payments, migrations, add-on lists) make it High. Formatting-only changes skip the AI unless High.
   - Low: one angle (safety). Medium: safety, overbuilding. High: safety, speed, overbuilding. Prompts are in `angles/`.
4. **Pairing:** Antigravity (`agy --mode plan`) when it's installed, else a fresh `claude -p --permission-mode plan` chat. It runs inside `sandbox-exec` (`reviewer.sb`): the workshop is read-only and secrets can't be read. If `git status` or `HEAD` changed anyway, the round fails.
5. **Proofs** (`check-review`): each blocking finding carries a one-line `Proof:`. It runs in a throwaway copy of the change, then of the code before it, inside `proof.sb`: no network, no secrets, writes only in its copy, 60 seconds. It blocks only if it fails on the change and passes before it. Everything else is a note.

## The loop

Flag → fix → check again:

- **Blocking:** fix it, add the proof as a test, commit, run `review` again.
- **Notes:** read them. Fix the true ones, or say in `plans/<job>/progress.md` why not.
- A new round sees only the commits.

## Break it on purpose

When a change is done, check that its tests would notice a bug:

    .agents/skills/reviewer/break-it <test command>     # one quoted string, or the words of it

It flips operators on the changed lines (`==`/`!=`, `<`/`<=`, `&&`/`||`, `and`/`or`, `-eq`/`-ne`, `True`/`False`, `exit 0`/`exit 1`) one at a time, in a throwaway copy, and runs the tests each time. Test files (`checks/`, `tests/`, `test_*`, `*_test.*`, `*.test.*`, `*.spec.*`) aren't flipped. Every flip the tests miss is listed: add a test that catches it.

## Eval (uses AI)

    .agents/skills/reviewer/eval planted   # must block on a planted bug
    .agents/skills/reviewer/eval clean     # must not block on a clean change

Run both after changing the prompt or the angles. Results go to `reviews/reviewer-eval.md`, or the file you name.

## Known limits

- A bug in brand-new code can't fail "before the change", because the code isn't there. Its finding stays a note: read notes on new code with care.
- Proofs see a plain copy: no git history, no network.
- "Comments only" reads lines, not the language: a `#` or `//` line inside a multi-line string counts as a comment. It only matters at Low or Medium risk.
- Time limits: `REINS_PROOF_SECONDS` (60) per proof, `REINS_BREAK_SECONDS` (300) per flip, `REINS_REVIEW_SECONDS` (900) per reviewer run.
