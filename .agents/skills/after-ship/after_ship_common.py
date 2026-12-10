import calendar
import json
import os
import re
import shutil
import signal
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


class ProcessCheckFailed(Exception):
    pass


def processes() -> list[tuple[int, int, int, float]]:
    res = subprocess.run(["/bin/ps", "-axo", "pid=,ppid=,pgid=,stat=,lstart="], capture_output=True, text=True,
                         env={"LC_ALL": "C", "TZ": "UTC0"}, timeout=20)
    if res.returncode != 0:
        raise ProcessCheckFailed("ps failed")
    rows = []
    for line in res.stdout.splitlines():
        parts = line.split(None, 4)
        try:
            if parts[3].startswith("Z"):
                continue
            started = calendar.timegm(time.strptime(parts[4].strip(), "%a %b %d %H:%M:%S %Y"))
            rows.append((int(parts[0]), int(parts[1]), int(parts[2]), float(started)))
        except (IndexError, ValueError):
            continue
    return rows


def born_at(pid: int) -> float:
    return next((start for p, _, _, start in processes() if p == pid), 0.0)


def boot_time() -> float:
    res = subprocess.run(["/usr/sbin/sysctl", "-n", "kern.boottime"], capture_output=True, text=True)
    match = re.search(r"sec = (\d+)", res.stdout)
    return float(match.group(1)) if match else time.time()


def group_alive(rows, pgid, born) -> bool:
    if not isinstance(pgid, int) or pgid <= 1 or isinstance(born, bool) or not isinstance(born, (int, float)) or born <= 0:
        return False
    if not any(group == pgid for _, _, group, _ in rows):
        return False
    leader = next((start for pid, _, _, start in rows if pid == pgid), None)
    if leader is not None:
        return abs(leader - born) <= 2
    return born >= boot_time()


def ours(pgid, born) -> bool:
    return group_alive(processes(), pgid, born)


def family(pgid, born) -> dict[int, float]:
    """The group's processes and everything they started, even ones that left the group."""
    rows = processes()
    if not group_alive(rows, pgid, born):
        return {}
    found = {pid: start for pid, _, group, start in rows if group == pgid}
    grew = True
    while grew:
        grew = False
        for pid, ppid, _, start in rows:
            if ppid in found and pid not in found and start >= born - 2:
                found[pid] = start
                grew = True
    return found


def still_running(members: dict[int, float]) -> dict[int, float]:
    alive = {pid: start for pid, _, _, start in processes()}
    return {pid: start for pid, start in members.items() if abs(alive.get(pid, -10.0) - start) <= 2}


def end_family(pgid, born) -> None:
    members = family(pgid, born)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for pid in still_running(members):
            try:
                os.kill(pid, sig)
            except OSError:
                pass
        for _ in range(30):
            if not still_running(members):
                return
            time.sleep(0.1)


def wide_listeners(pids) -> list[str]:
    pids = sorted(pids)
    if not pids:
        return []
    found = []
    for proto in (["-iTCP", "-sTCP:LISTEN"], ["-iUDP"]):
        try:
            res = subprocess.run(["/usr/sbin/lsof", "-a", "-p", ",".join(map(str, pids)), *proto, "-n", "-P", "-F", "n"],
                                 capture_output=True, text=True, timeout=20)
        except (OSError, subprocess.TimeoutExpired) as err:
            raise ProcessCheckFailed(f"lsof didn't run: {err}")
        if res.returncode not in (0, 1):
            raise ProcessCheckFailed(f"lsof failed ({res.returncode})")
        for line in res.stdout.splitlines():
            if not line.startswith("n"):
                continue
            local = line[1:].split("->", 1)[0]
            if not local.startswith(LOOPBACK_HOSTS):
                found.append(local)
    return found


def now(arg: float | None) -> float:
    return float(arg) if arg is not None else time.time()
