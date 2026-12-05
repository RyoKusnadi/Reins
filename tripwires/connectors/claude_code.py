import json
import sys

sys.dont_write_bytecode = True


def actions(tool, args):
    path = args.get("file_path") or args.get("notebook_path")
    if tool == "Bash":
        return [("shell", args.get("command", ""))]
    if tool == "Read":
        return [("read", path or "")]
    if tool in ("Write", "Edit", "MultiEdit", "NotebookEdit"):
        return [("read", path or ""), ("write", path or "")]
    if tool == "Grep":
        return [("read", args.get("path") or ""), ("read", args.get("glob") or "")]
    if tool == "Glob":
        return [("read", args.get("path") or "")]
    return []


def main():
    try:
        from main_guard import load

        guard = load()
        event = json.load(sys.stdin)
        problem = guard.check(actions(event.get("tool_name", ""), event.get("tool_input") or {}), event.get("cwd"))
    except Exception as error:
        problem = f"Tripwire: the safety check itself failed ({error}). Stop and tell a human."
    if problem:
        print(problem, file=sys.stderr)
        sys.exit(2)


main()
