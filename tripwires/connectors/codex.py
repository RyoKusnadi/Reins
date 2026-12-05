import json
import re
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

PATCH_FILE = re.compile(r"^\*\*\* (Add File|Update File|Delete File|Move to): (.+)$", re.M)


def actions(tool, args):
    command = args.get("command", "")
    if isinstance(command, list):
        command = " ".join(command)
    if tool == "Bash":
        return [("shell", command)]
    if tool in ("apply_patch", "Edit", "Write"):
        found = []
        for kind, path in PATCH_FILE.findall(command):
            found.append(("read", path.strip()))
            found.append(("delete" if kind == "Delete File" else "write", path.strip()))
        return found
    return []


def main():
    try:
        import guard
        event = json.load(sys.stdin)
        problem = guard.check(actions(event.get("tool_name", ""), event.get("tool_input") or {}), event.get("cwd"))
    except Exception as error:
        problem = f"Tripwire: the safety check itself failed ({error}). Stop and tell a human."
    if problem:
        print(problem, file=sys.stderr)
        sys.exit(2)


main()
