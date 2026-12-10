---
name: video
description: Record a short private demo clip of the real app with Playwright and ffmpeg, then check its length, size, frames and captions. Clips stay on this Mac.
---

# Video playbook

## The kind

A 15 to 60 second MP4 of the real app, with captions from a script. Private: it never enters git and is never posted.

## Brief

- Which job's app to show, and a caption script: one line per step.
- The steps use only screens the app already has.

## May read

The brief, the job copy and the running app on this Mac. No secrets.

## Result goes

`videos/<job>.mp4`. The folder is in `.gitignore`. Write nothing else.

## Done checks

    .agents/skills/video/record JOB
    .agents/skills/video/check videos/JOB.mp4

`check` uses ffprobe and fails on any of these:

- a clip shorter than 15 s or longer than 60 s
- the wrong resolution
- blank frames
- captions that don't match the script

It also fails when `git status` or the index shows any video file. `posting` refuses anything in `videos/`.

Playwright, ffmpeg and ffprobe must already be installed. A missing tool fails the check. It never installs anything.

## You judge

Whether the clip shows the right thing, reads well and is worth keeping.

## Needs your yes

- Showing the clip to anyone. A post would need its own yes.
- Recording an app that holds real data.
