import fcntl
import json
import os
import re
import tempfile
from pathlib import Path

TOOLS = ("claude", "agy")
PLUGS = {
    "claude": (".claude/settings.json", "tripwires/connectors/claude_code.py"),
    "agy": (".agents/hooks.json", "tripwires/connectors/antigravity.py"),
    "codex": (".codex/hooks.json", "tripwires/connectors/codex.py"),
    "cursor": (".cursor/hooks.json", "tripwires/connectors/cursor.py"),
    "copilot": (".github/hooks/reins.json", "tripwires/connectors/copilot.py"),
    "opencode": (".opencode/plugins/reins.js", "tripwires/connectors/opencode.py"),
}
LOGIN_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})$")
JOB_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
RISKS = ("low", "medium", "high")


class Refused(Exception):
    pass


def read_json_file(path: Path):
    if path.is_symlink() or not path.is_file():
        return None
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        raise Refused(f"{path.name} can't be read as JSON")


def hands_settings(repo: Path, key: str) -> dict:
    data = read_json_file(repo / ".reins" / "settings.json")
    hands = data.get("hands") if isinstance(data, dict) else None
    section = hands.get(key) if isinstance(hands, dict) else None
    return section if isinstance(section, dict) else {}


def plug_is_on(repo: Path, tool: str) -> bool:
    config, plug = PLUGS[tool]
    path = repo / config
    if path.is_symlink() or not path.is_file() or not (repo / plug).is_file():
        return False
    try:
        return plug in path.read_text(encoding="utf-8")
    except OSError:
        return False


def takeover_plan(repo: Path, current_tool: str) -> tuple[dict | None, str]:
    try:
        cfg = hands_settings(repo, "takeover")
    except Refused as err:
        return None, str(err)
    if cfg.get("on") is not True:
        return None, "takeover is off"
    other = cfg.get("tool")
    if other not in TOOLS or other == current_tool:
        return None, f"takeover must name the other tool than {current_tool}"
    if not plug_is_on(repo, other):
        return None, f"the {other} tripwire plug is not switched on"
    tokens, turns = cfg.get("max_tokens", 100000), cfg.get("max_turns", 20)
    for val in (tokens, turns):
        if isinstance(val, bool) or not isinstance(val, int) or val < 1:
            return None, "takeover max_tokens and max_turns must be whole numbers above 0"
    return {"tool": other, "max_tokens": tokens, "max_turns": turns}, ""


def state_path(repo: Path, job: str) -> Path:
    return repo / ".reins" / "state" / f"{job}.json"


def read_state(repo: Path, job: str) -> dict:
    try:
        data = read_json_file(state_path(repo, job))
    except Refused:
        return {}
    return data if isinstance(data, dict) else {}


def update_state(repo: Path, job: str, change) -> dict:
    path = state_path(repo, job)
    lock_fd = os.open(str(path.parent / f"{job}.lock"), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        data = read_state(repo, job)
        change(data)
        fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(json.dumps(data, indent=2) + "\n")
        os.replace(tmp, path)
        return data
    finally:
        os.close(lock_fd)


def add_builder(repo: Path, job: str, tool: str) -> None:
    if not state_path(repo, job).is_file():
        return
    def change(data: dict) -> None:
        seen = data.get("builders")
        seen = [t for t in seen if t in TOOLS] if isinstance(seen, list) else []
        if tool not in seen:
            seen.append(tool)
        data["builders"] = seen
    update_state(repo, job, change)


def asker_for(repo: Path, job: str) -> str | None:
    try:
        ask = read_json_file(repo / "plans" / job / "ask.json")
    except Refused:
        ask = None
    found = ask.get("author") if isinstance(ask, dict) else None
    if not (isinstance(found, str) and LOGIN_RE.fullmatch(found)):
        try:
            found = hands_settings(repo, "github").get("asker")
        except Refused:
            found = None
    return found if isinstance(found, str) and LOGIN_RE.fullmatch(found) else None
