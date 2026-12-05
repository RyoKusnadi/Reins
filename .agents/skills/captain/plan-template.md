# Plan: <job>

## Ask

<The human's ask, in one sentence.>

## Done

| # | Done when | How it's checked |
| --- | --- | --- |
| 1 | <Something a person would notice.> | <`checks/<name>.sh`, or what the human does.> |

The checks are written first and must fail before the build starts. After the human's yes they lock.

## Rules that always hold

- <Something that must never happen, in any order of steps.>

## TLA+ check

<Only for jobs with timing, money, or two things at once. Otherwise: "Not needed: <why>.">

## Steps

1. **<Short name>:** <one small step, checked before the next.>

## Risk

Medium. <Why. The fixed floor in the captain skill can only raise this, never lower it.>

## Areas it touches

<Folders and files.>

## Needs your yes

- <Every action from the always-ask list: add-ons, database changes, logins, deleting data, spending, posting, going live, merging.>
