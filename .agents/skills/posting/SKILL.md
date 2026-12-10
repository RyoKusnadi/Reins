---
name: posting
description: Prepare a public post as an exact preview with a hash. Only a human's yes on that hash lets it go out, never in a night run.
---

# Posting playbook

## The kind

A post, message or announcement that will leave the machine. Only `posting/send` sends, and only after your yes.

## Brief

- What to say, who it is for, and which target (a name set in `.reins/settings.json`).
- The item is a file in the project. It is never a video from `videos/`.

## May read

The brief and the item. Nothing else. No secrets, no logins: this skill holds none.

## Result goes

A preview file with exactly what goes out, where it goes and its hash. Every send is logged in `memory/posts.md`.

## Done checks

    .agents/skills/posting/preview ITEM --to TARGET

- It writes the preview and prints its hash.
- It scans the preview for keys and passwords and fails when it finds one.
- It refuses anything inside `videos/`.

`posting/send` runs only the command you set for the target in `.reins/settings.json`. It starts only when you approved that exact hash in the app. It never runs in a night run.

## You judge

Tone, timing, audience and whether it should be said at all.

## Needs your yes

- Every post: the exact preview hash, approved in the app.
- Each new target, and any login it needs.
