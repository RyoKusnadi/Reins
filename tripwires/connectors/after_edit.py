import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True

PATCH_FILE = re.compile(r"^\*\*\* (Add File|Update File|Move to): (.+)$", re.M)


def extract_targets(event: dict, forced_tool: str | None) -> tuple[list[str], str | None, str]:
    if "toolCall" in event:
        call = event.get("toolCall") or {}
        args = call.get("args") or {}
        path = args.get("Path") or args.get("AbsolutePath") or args.get("TargetFile") or ""
        cwd = args.get("Cwd") or event.get("cwd") or (event.get("workspacePaths") or [None])[0]
        return ([path] if path else []), cwd, forced_tool or "agy"

    if "toolArgs" in event:
        tool_name = str(event.get("toolName") or "").lower()
        if tool_name and tool_name not in ("create", "edit"):
            return [], event.get("cwd"), forced_tool or "copilot"
        args = event.get("toolArgs") or {}
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except json.JSONDecodeError:
                args = {}
        path = args.get("path") or args.get("file_path") or args.get("filePath") or ""
        return ([path] if path else []), event.get("cwd"), forced_tool or "copilot"

    if "args" in event:
        args = event.get("args") or {}
        path = args.get("filePath") or args.get("path") or ""
        return ([path] if path else []), args.get("workdir") or event.get("directory"), forced_tool or "opencode"

    if "tool_input" in event:
        args = event.get("tool_input") or {}
        tool_name = str(event.get("tool_name") or "")
        if "command" in args and tool_name in ("apply_patch", "Edit", "Write"):
            cmd = args.get("command", "")
            if isinstance(cmd, list):
                cmd = " ".join(cmd)
            paths = [p.strip() for _, p in PATCH_FILE.findall(cmd)]
            return paths, event.get("cwd"), forced_tool or "codex"
        roots = event.get("workspace_roots") or [None]
        path = args.get("file_path") or args.get("notebook_path") or args.get("path") or args.get("target_file") or ""
        cwd = args.get("working_directory") or event.get("cwd") or roots[0]
        default_kind = "cursor" if "workspace_roots" in event else ("codex" if tool_name == "apply_patch" else "claude")
        return ([path] if path else []), cwd, forced_tool or default_kind

    if "file_path" in event:
        roots = event.get("workspace_roots") or [None]
        path = event.get("file_path") or ""
        return ([path] if path else []), event.get("cwd") or roots[0], forced_tool or "cursor"

    return [], event.get("cwd"), forced_tool or "unknown"


def find_gate(path_str: str, cwd: str | None) -> Path | None:
    copy = Path(__file__).resolve().parent.parent.parent
    jobs_dir = copy / ".reins" / "jobs"
    for candidate in (path_str, cwd):
        if not candidate:
            continue
        resolved = Path(os.path.realpath(candidate))
        if jobs_dir == resolved or jobs_dir in resolved.parents:
            rel = resolved.relative_to(jobs_dir)
            if rel.parts:
                gate = jobs_dir / rel.parts[0] / ".agents" / "skills" / "gates" / "after-edit"
                if gate.is_file() and os.access(gate, os.X_OK):
                    return gate
    gate = copy / ".agents" / "skills" / "gates" / "after-edit"
    if gate.is_file() and os.access(gate, os.X_OK):
        return gate
    return None


def exit_with_failures(failures: list[str], kind: str) -> None:
    for line in failures[:5]:
        print(line, file=sys.stderr)
    if kind == "agy":
        print(json.dumps({"decision": "allow"}))
    elif kind in ("claude", "codex"):
        sys.exit(2)
    else:
        sys.exit(1)


def main():
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--tool", choices=("agy", "claude", "codex", "cursor", "copilot", "opencode"))
    args, _ = parser.parse_known_args()

    kind = args.tool or "unknown"
    try:
        raw = sys.stdin.read()
        event = json.loads(raw) if raw.strip() else {}
        paths, cwd, kind = extract_targets(event, args.tool)
        if not paths:
            if kind == "agy":
                print(json.dumps({"decision": "allow"}))
            return

        failures = []
        for path_str in paths:
            gate = find_gate(path_str, cwd)
            if gate is None:
                continue
            target = Path(path_str)
            if not target.is_absolute() and cwd:
                target = Path(cwd) / target
            try:
                res = subprocess.run([str(gate), str(target)], capture_output=True, text=True, timeout=25)
            except subprocess.TimeoutExpired:
                failures.append(f"FAIL after-edit ({path_str}): timed out after 25s")
                failures.append("Fix: run checks/run manually or narrow the edit.")
                continue
            if res.returncode != 0:
                lines = (res.stdout + "\n" + res.stderr).strip().splitlines()[:5]
                failures.extend(lines or [f"FAIL after-edit ({path_str}): exit {res.returncode}"])

        if failures:
            exit_with_failures(failures, kind)
        elif kind == "agy":
            print(json.dumps({"decision": "allow"}))
    except Exception as err:
        print(f"after-edit connector note: {err}", file=sys.stderr)
        if kind == "agy":
            print(json.dumps({"decision": "allow"}))


main()
