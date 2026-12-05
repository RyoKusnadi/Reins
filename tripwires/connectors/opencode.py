import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))


def actions(tool, args):
    path = args.get("filePath") or args.get("path") or ""
    if tool == "bash":
        return [("shell", args.get("command", ""))]
    if tool in ("read", "grep", "glob", "list"):
        return [("read", path)]
    if tool in ("write", "edit", "patch"):
        return [("read", path), ("write", path)]
    return []


def main():
    try:
        import guard
        event = json.load(sys.stdin)
        args = event.get("args") or {}
        problem = guard.check(actions(event.get("tool", ""), args), args.get("workdir") or event.get("directory"))
    except Exception as error:
        problem = f"Tripwire: the safety check itself failed ({error}). Stop and tell a human."
    print(json.dumps({"deny": problem} if problem else {}))


main()
