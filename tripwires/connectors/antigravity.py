import json
import sys

sys.dont_write_bytecode = True


def actions(tool, args):
    path = args.get("Path") or args.get("AbsolutePath") or args.get("TargetFile") or ""
    if tool == "run_command":
        return [("shell", args.get("CommandLine", ""))]
    if tool in ("read_file", "view_file"):
        return [("read", path)]
    if tool in ("write_file", "edit_file", "write_to_file", "replace_file_content", "multi_replace_file_content"):
        return [("read", path), ("write", path)]
    return []


def main():
    try:
        from main_guard import load

        guard = load()
        event = json.load(sys.stdin)
        call = event.get("toolCall") or {}
        args = call.get("args") or {}
        cwd = args.get("Cwd") or event.get("cwd") or (event.get("workspacePaths") or [None])[0]
        problem = guard.check(actions(call.get("name", ""), args), cwd)
    except Exception as error:
        problem = f"Tripwire: the safety check itself failed ({error}). Stop and tell a human."
    if problem:
        print(json.dumps({"decision": "deny", "reason": problem}))
    else:
        print(json.dumps({"decision": "allow"}))


main()
