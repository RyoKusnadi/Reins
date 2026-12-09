import json
import re
import time
from datetime import datetime, timedelta
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

MARGIN_SECONDS = 300
UNREAD_WAIT_SECONDS = 3600
LONGEST_WAIT_SECONDS = 8 * 24 * 3600
EXIT_PAUSED = 75
PROBE_PROMPT = "Reply with the single word ok."

LIMIT_RE = re.compile(
    r"^\s*(?:error:\s*)?(?:claude(?: ai)?\s+)?"
    r"(?:(?:usage|session|weekly|opus|sonnet|\d+-hour) limit reached"
    r"|you(?:'|\u2019)ve hit your (?:[\w-]+ )?limit"
    r"|you(?:'|\u2019)re out of extra usage)",
    re.I | re.M,
)
EPOCH_RE = re.compile(r"limit reached\|(\d{9,13})\b", re.I)
TAIL_LINES = 10
RESET_RE = re.compile(
    r"reset(?:s|s at| at)?\s+(?:on\s+)?"
    r"(?:(mon|tue|wed|thu|fri|sat|sun)[a-z]*\s+)?"
    r"(?:at\s+)?(\d{1,2})(?::(\d{2}))?\s*(am|pm)"
    r"(?:\s*\(([A-Za-z_]+(?:/[A-Za-z0-9_+-]+)*)\))?",
    re.I,
)
DAYS = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
SESSION_RE = re.compile(r"^[A-Za-z0-9-]{8,64}$")


def zone_of(name: str | None):
    if name:
        try:
            return ZoneInfo(name)
        except (ZoneInfoNotFoundError, ValueError):
            pass
    return datetime.now().astimezone().tzinfo


def next_reset(match: re.Match, now: float) -> float:
    day, hour, minute, half, zone = match.groups()
    if not 1 <= int(hour) <= 12:
        raise ValueError("bad hour")
    hour = int(hour) % 12 + (12 if half.lower() == "pm" else 0)
    minute = int(minute or 0)
    if minute > 59:
        raise ValueError("bad time")
    here = datetime.fromtimestamp(now, zone_of(zone))
    when = here.replace(hour=hour, minute=minute, second=0, microsecond=0)
    if day:
        when += timedelta(days=(DAYS.index(day.lower()[:3]) - when.weekday()) % 7)
        if when <= here:
            when += timedelta(days=7)
    elif when <= here:
        when += timedelta(days=1)
    return when.timestamp()


def tail(text: str) -> list[str]:
    return [line for line in (text or "").splitlines() if line.strip()][-TAIL_LINES:]


def limit_text(stdout: str, stderr: str) -> str:
    parts = tail(stderr)
    try:
        result = json.loads(stdout)
    except ValueError:
        result = None
    if isinstance(result, dict):
        if result.get("is_error") and isinstance(result.get("result"), str):
            parts.append(result["result"])
    else:
        parts.extend(tail(stdout))
    return "\n".join(parts)


def read_limit(text: str, failed: bool, now: float | None = None) -> dict | None:
    if not failed or not text or not LIMIT_RE.search(text):
        return None
    now = time.time() if now is None else now
    reset, read = None, False
    epoch = EPOCH_RE.search(text)
    if epoch:
        stamp = float(epoch.group(1))
        reset, read = (stamp / 1000 if stamp > 1e11 else stamp), True
    else:
        found = RESET_RE.search(text)
        if found:
            try:
                reset, read = next_reset(found, now), True
            except ValueError:
                reset = None
    if reset is None or reset - now > LONGEST_WAIT_SECONDS:
        reset, read = now + UNREAD_WAIT_SECONDS - MARGIN_SECONDS, False
    reset = max(reset, now)
    return {"reset_at": int(reset), "resume_at": int(reset + MARGIN_SECONDS), "read": read}


def session_of(output: str) -> str | None:
    candidates = [output] + output.splitlines()[::-1]
    for chunk in candidates:
        try:
            val = json.loads(chunk)
        except ValueError:
            continue
        if isinstance(val, dict):
            sid = val.get("session_id")
            if isinstance(sid, str) and SESSION_RE.fullmatch(sid):
                return sid
    return None
