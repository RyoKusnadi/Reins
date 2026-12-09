import json
import os
import re
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

HERE = Path(os.path.realpath(__file__)).parent
WORKSHOP = HERE.parent.parent.parent
JOB_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")


class Refused(Exception):
    pass


def resolve_repo(arg: str | None) -> Path:
    if arg:
        repo = Path(arg).resolve()
    else:
        res = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], capture_output=True, text=True)
        if res.returncode != 0:
            raise Refused("not inside a git repo; pass --repo")
        repo = Path(res.stdout.strip()).parent.resolve()
    if not (repo / ".git").exists():
        raise Refused(f"not a main copy: {repo}")
    return repo


def check_job(job: str) -> str:
    if not JOB_RE.fullmatch(job):
        raise Refused(f"a bad job name: {job!r}")
    return job


def settings(repo: Path, key: str) -> dict:
    path = repo / ".reins" / "settings.json"
    if not path.is_file() or path.is_symlink():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError) as err:
        raise Refused(f".reins/settings.json can't be read: {err}")
    section = data.get(key) if isinstance(data, dict) else None
    return section if isinstance(section, dict) else {}


def number(section: dict, key: str, default: float, low: float, high: float) -> float:
    val = section.get(key, default)
    if isinstance(val, bool) or not isinstance(val, (int, float)) or not low <= val <= high:
        raise Refused(f"settings: {key} must be a number from {low} to {high}")
    return val


def command(section: dict, key: str) -> list[str] | None:
    val = section.get(key)
    if val is None:
        return None
    if not isinstance(val, list) or not val or not all(isinstance(v, str) and v for v in val):
        raise Refused(f"settings: {key} must be a list of words, like [\"npm\", \"run\", \"dev\"]")
    return list(val)


def board_jobs(repo: Path) -> dict[str, dict]:
    path = repo / ".reins" / "board" / "board.json"
    if not path.is_file():
        return {}
    try:
        board = json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError):
        return {}
    jobs = board.get("jobs", []) if isinstance(board, dict) else []
    return {j["id"]: j for j in jobs if isinstance(j, dict) and isinstance(j.get("id"), str)}


def find_board() -> list[str]:
    explicit = os.environ.get("REINS_BOARD")
    if explicit and Path(explicit).is_file():
        return [explicit]
    built = WORKSHOP / "core" / "target" / "debug" / "reins-board"
    if built.is_file():
        return [str(built)]
    found = shutil.which("reins-board")
    if found:
        return [found]
    raise Refused("reins-board isn't built; run cargo build in core/")


def write_json(path: Path, value) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(value, fh, indent=2)
            fh.write("\n")
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def read_json(path: Path) -> dict | None:
    if not path.is_file() or path.is_symlink():
        return None
    try:
        val = json.loads(path.read_text(encoding="utf-8"))
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None
    return val if isinstance(val, dict) else None


LOOPBACK_HOSTS = ("127.", "[::1]", "localhost")


def wide_listeners(pgid: int) -> list[str]:
    found = []
    for proto in (["-iTCP", "-sTCP:LISTEN"], ["-iUDP"]):
        res = subprocess.run(["/usr/sbin/lsof", "-a", "-g", str(pgid), *proto, "-n", "-P", "-F", "n"], capture_output=True, text=True, timeout=20)
        for line in res.stdout.splitlines():
            if not line.startswith("n"):
                continue
            local = line[1:].split("->", 1)[0]
            if not local.startswith(LOOPBACK_HOSTS):
                found.append(local)
    return found


def now(arg: float | None) -> float:
    return float(arg) if arg is not None else time.time()
