import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))


def path_of(args):
    for key in ("path", "file_path", "filePath"):
        if args.get(key):
            return args[key]
    return ""


def actions(tool, args):
    if tool == "bash":
        return [("shell", args.get("command", ""))]
    if tool in ("view", "grep", "glob"):
        return [("read", path_of(args))]
    if tool in ("create", "edit"):
        return [("read", path_of(args)), ("write", path_of(args))]
    return []


def main():
    try:
        import guard
        event = json.load(sys.stdin)
        args = event.get("toolArgs") or {}
        if isinstance(args, str):
            args = json.loads(args)
        problem = guard.check(actions(event.get("toolName", ""), args), event.get("cwd"))
    except Exception as error:
        problem = f"Tripwire: the safety check itself failed ({error}). Stop and tell a human."
    if problem:
        print(json.dumps({"permissionDecision": "deny", "permissionDecisionReason": problem}))
    else:
        print(json.dumps({"permissionDecision": "allow"}))


main()
