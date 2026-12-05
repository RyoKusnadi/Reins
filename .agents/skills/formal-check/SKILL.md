---
name: formal-check
description: Checks a design with TLA+ before any code is written, by trying every order of steps. Use for plans with timing, money, or two things happening at once. Draws the state picture, with a red path when a rule breaks.
---

# Formal check

## When

The captain asks for one when a job has timing, money, or two things happening at once: two teammates, a slow network, a retry, a double tap.

## How

1. **Rules:** write what must never be true as invariants (`INVARIANTS`, e.g. `NoTwoOwners`), and what a step must never do as action properties (`PROPERTY`, e.g. `OwnerStays == [][...]_vars`). Give each rule a broken copy of the model that breaks it.
2. **Tiny model:** write `plans/<job>/Model.tla` and `Model.cfg`. Keep it small: two actors and two things are enough to find most bugs. Model the design, not the code.
3. **Every order:**

       .agents/skills/formal-check/run plans/<job>/Model.tla plans/<job>/check

   - `pass: ...` (exit 0): `check/picture.svg` lists every rule that holds.
   - `FAIL <rule> breaks after N steps` (exit 1): `check/story.md` is the bug story, step by step, and `check/picture.svg` draws it as a red path.
   - `setup: ...` (exit 2): Java, the checker or the model is missing or broken.
4. **Fix and check again** until it passes. Put the failing picture and the passing one in the plan, so the human sees what was caught.
5. **Must be able to fail:** break the model on purpose once. The check must catch it.
6. **Stays in sync:** each rule also becomes a test in the code.

The checker runs in a temporary folder. Nothing is written next to the model except the `check/` output.

## Example

`examples/job-board/` holds the job board, with two teammates and two jobs:

- `BoardBuggy.tla`: look for a free job, then take it in a second step. Fails `NoTwoOwners`: both teammates see the same job free, and both take it.
- `BoardSteal.tla`: take a job without checking it's free. Fails `OwnerStays`: a second take replaces the first owner.
- `BoardFixed.tla`: take a free job in one step; a human can hand it back. Passes `NoTwoOwners` and `OwnerStays`.

`checks/formal-check.sh` runs all three every time `checks/run` runs, and checks that `run` refuses to start without the jar's pin.

`run` exits 1 when a rule breaks: an invariant, an action property, a temporal property, or a deadlock when `CHECK_DEADLOCK` is on. It exits 2 when the checker can't run at all.

## Tools

A human installs these once:

    brew install openjdk@25
    mkdir -p ~/.reins/tools
    curl -fL -o ~/.reins/tools/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar

`tla2tools.sha256` pins the build: `run` refuses any other. `REINS_JAVA` and `REINS_TLA_JAR` point elsewhere if needed.
