import os
import plistlib
import subprocess
import sys
import tempfile
from datetime import date, datetime
from pathlib import Path


def resolve_repo(repo_arg: str | None) -> Path:
    if repo_arg:
        return Path(os.path.realpath(repo_arg))
    if os.environ.get("REINS_MAIN"):
        return Path(os.path.realpath(os.environ["REINS_MAIN"]))
    try:
        res = subprocess.run(
            ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True,
            text=True,
            timeout=15,
        )
        if res.returncode == 0 and res.stdout.strip():
            return Path(os.path.realpath(res.stdout.strip())).parent
    except (OSError, subprocess.SubprocessError):
        pass
    return Path(os.path.realpath(os.getcwd()))


def atomic_write_bytes(path: Path, data: bytes, prefix: str = ".reins.") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=prefix, dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp_name, path)
    except Exception:
        if os.path.exists(tmp_name):
            os.unlink(tmp_name)
        raise


def validate_iso_date(raw: str, label: str = "--date") -> date:
    try:
        return datetime.strptime(raw, "%Y-%m-%d").date()
    except ValueError as err:
        print(f"invalid {label} '{raw}': {err}", file=sys.stderr)
        sys.exit(2)


def build_launchd_plist(
    label: str,
    script: Path,
    repo: Path,
    extra_args: list[str],
    hour: int,
    minute: int,
) -> str:
    home = str(Path.home())
    payload = {
        "Label": label,
        "ProgramArguments": ["/opt/homebrew/bin/python3", str(script), "--repo", str(repo), *extra_args],
        "StartCalendarInterval": [{"Hour": hour, "Minute": minute}],
        "EnvironmentVariables": {
            "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "REINS_MAIN": str(repo),
            "REINS_NIGHT": "1",
        },
        "WorkingDirectory": str(repo),
        "StandardOutPath": f"{home}/Library/Logs/{label}.out.log",
        "StandardErrorPath": f"{home}/Library/Logs/{label}.err.log",
        "ThrottleInterval": 60,
    }
    return plistlib.dumps(payload, sort_keys=False).decode("utf-8")
