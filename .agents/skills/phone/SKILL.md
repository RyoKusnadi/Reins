---
name: phone
description: Phone alerts (ntfy or Pushover) when a job waits for you, and Telegram chat messages from you as draft jobs.
---

# Phone

Plain code, no AI. The phone sees only a job id and its state. A job made from an ask takes its id from the ask's first words, so those words can show up in an alert. A chat message only makes a draft; plans and merges are approved in the desktop app.

## Tools

- `phone [--repo <main>] [--config <json>] alert [--dry-run]`
  - Sends one message per job and state that waits for you: `plan waits for your yes`, `verified, waits for your merge`, `parked, needs you`.
  - The ledger `.reins/state/phone-sent.json` stops repeats. A job that comes back to the same state later is sent again.
  - The token comes from `REINS_PHONE_TOKEN`: optional for ntfy (`Authorization: Bearer`), required for Pushover.
- `phone [--repo <main>] [--config <json>] chat [--wait 0..50]`
  - Polls Telegram's `getUpdates` once, with the offset in `.reins/state/phone-chat.json`.
  - Only a private-chat text from `chat.owner_id` becomes a draft, through `reins-board ask --source phone`, and the owner gets a one-line reply.
  - Anyone else, groups, and `/commands` are ignored without a reply.
  - The token comes from `REINS_CHAT_TOKEN`.
- `phone [--repo <main>] plist [--interval 60]`
  - Addresses must be plain https (http only on loopback), with no `@` or `\`. Redirects are refused.
  - Prints a launchd timer that runs both commands under `secrets run`. It never installs it.

## Config: `.reins/phone.json`

```json
{
  "alert": {"service": "ntfy", "url": "https://ntfy.sh/<long-random-topic>"},
  "chat": {"api": "https://api.telegram.org", "owner_id": 123456789}
}
```

For Pushover: `"alert": {"service": "pushover", "url": "https://api.pushover.net/1/messages.json", "user": "<your user key>"}`. Every address must be `https://`. Plain `http://` works only on loopback, for tests.

## Turning it on (a human does this)

1. Make an ntfy topic with a long random name, or a Pushover app. Make a Telegram bot with @BotFather, and find your user id.
2. Put the tokens in the keychain: service `reins`, accounts `phone-alert-token` and `phone-chat-token`.
3. Write `.reins/phone.json`.
4. `phone plist > ~/Library/LaunchAgents/com.reins.phone.plist`, then `launchctl load` it. The timer sets `REINS_HANDS_ON=1` for itself only, because `secrets run` reads the real keychain only for a human. The timer is yours: it runs no AI, only this script.
