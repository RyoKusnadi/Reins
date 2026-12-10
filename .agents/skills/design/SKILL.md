---
name: design
description: Make an HTML mockup that passes locked design checks at phone and desktop widths. Use when the job's result is a screen or page design.
---

# Design playbook

## The kind

A static HTML mockup, drawn only with the colours in its token file.

## Brief

- One mockup file `<name>.html` and a `tokens.css` next to it. The tokens are CSS variables: `--ink: #111111;`.
- The brief names the screen, who uses it and what they do there. Ask when it is missing.

## May read

The brief, the project's existing screens and `tokens.css`. Nothing outside the project, no secrets.

## Result goes

`plans/<job>/design/` (or the folder the plan names). Screenshots land in `.design/<name>/` beside the mockup. Never write anywhere else.

## Done checks

    .agents/skills/design/check plans/<job>/design/<name>.html

It opens the page in headless Chrome at 390 and 1280 px and fails on any of these:

- a console error, or no screenshot saved
- sideways scrolling
- text below 4.5:1 contrast (3:1 for large text)
- an image with no `alt` attribute, or an input with no label
- a colour that isn't in the token file
- more than 1% of pixels differing from the approved baseline (`--max-diff` changes it)

`design/approve <page>` makes the last passing screenshots the baseline. A human runs it after looking at them. It refuses when the last check had any other problem.

Playwright must already be installed under the global node. A missing tool fails the check. It never installs anything.

## You judge

Whether it looks right: layout, hierarchy, tone, spacing, wording. The checks can't see these.

## Needs your yes

- Approving a baseline.
- New fonts, images or code from outside.
- Putting the design live.
