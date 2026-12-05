import json
import sys
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))


def path_of(args):
    for key in ("file_path", "path", "filePath", "target_file", "targetFile"):
        if args.get(key):
            return args[key]
    return ""


def actions(event):
    name = event.get("hook_event_name", "")
    if name == "beforeShellExecution":
        return [("shell", event.get("command", ""))]
    if name == "beforeReadFile":
        return [("read", event.get("file_path", ""))]
    tool, args = event.get("tool_name", ""), event.get("tool_input") or {}
    if tool == "Shell":
        return [("shell", args.get("command", ""))]
    if tool in ("Read", "Grep"):
        return [("read", path_of(args))]
    if tool == "Write":
        return [("read", path_of(args)), ("write", path_of(args))]
    if tool == "Delete":
        return [("delete", path_of(args))]
    return []


def cwd_of(event):
    args = event.get("tool_input") or {}
    roots = event.get("workspace_roots") or [None]
    return args.get("working_directory") or event.get("cwd") or roots[0]


def main():
    try:
        import guard
        event = json.load(sys.stdin)
        problem = guard.check(actions(event), cwd_of(event))
    except Exception as error:
        problem = f"Tripwire: the safety check itself failed ({error}). Stop and tell a human."
    if problem:
        print(json.dumps({"permission": "deny", "user_message": problem, "agent_message": problem}))
    else:
        print(json.dumps({"permission": "allow"}))


main()
