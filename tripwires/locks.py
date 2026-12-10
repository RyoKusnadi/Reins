import fnmatch
import json
import re
from pathlib import Path

ADDON_FILES = {
    "package.json", "package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml", "yarn.lock",
    "bun.lockb", "cargo.toml", "cargo.lock", "pyproject.toml", "pipfile", "pipfile.lock",
    "go.mod", "go.sum", "brewfile", "brewfile.lock.json", "gemfile", "gemfile.lock", "composer.json",
    "pins.lock", ".mcp.json",
}
AUTH_SEGMENTS = {"auth", "login", "oauth", "password", "passwords", "permissions", "token", "tokens"}
DB_SEGMENTS = {"migrations", "migration"}
DATA_EXTS = (".db", ".sqlite", ".sqlite3", ".sql")
SQL_WRITE_RE = re.compile(r"\b(DROP|ALTER|TRUNCATE|DELETE|INSERT|UPDATE|CREATE)\b", re.I)
SETUID_RE = re.compile(r"(?:^[ugoa]*\+[rwxXstugo]*s|^0?[2467][0-7]{3}$)")


def load_lock(job_name: str, main_dir: Path) -> dict | None:
    if not job_name:
        return None
    lock_file = main_dir / ".reins" / "locks" / f"{job_name}.json"
    if not lock_file.is_file():
        return None
    try:
        data = json.loads(lock_file.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {"_corrupt": True}
    except (OSError, json.JSONDecodeError):
        return {"_corrupt": True}


def locked_check_problem(rel: str, job_name: str | None, main_dir: Path) -> str | None:
    if not job_name:
        return None
    lock = load_lock(job_name, main_dir)
    if not lock:
        return None
    if lock.get("_corrupt"):
        return f"Tripwire: lock file for job '{job_name}' is unreadable or corrupt. Stop and ask a human."
    done_checks = lock.get("done_checks") or {}
    if rel in done_checks:
        return (
            f"Tripwire: '{rel}' is a locked Done check for job '{job_name}'. "
            "Changing a locked check needs a new human yes (REINS_HANDS_ON=1)."
        )
    return None


def always_ask_category(rel: str, verb: str) -> str | None:
    parts = [p for p in rel.lower().split("/") if p and p != "."]
    if not parts:
        return None
    name = parts[-1]
    stem = name.split(".", 1)[0]

    if name in ADDON_FILES or fnmatch.fnmatchcase(name, "requirements*.txt"):
        return "add-ons"
    if any(seg in DB_SEGMENTS for seg in parts) or name == "schema.sql" or (
        name.endswith(".sql") and any(seg in ("db", "sql", "migrations", "migration") for seg in parts)
    ):
        return "database"
    if any(seg in AUTH_SEGMENTS for seg in parts[:-1]) or stem in AUTH_SEGMENTS:
        return "auth"
    if verb in ("deleting", "moving") and (name.endswith(DATA_EXTS) or "data" in parts):
        return "delete-data"
    if verb == "writing_truncate" and (name.endswith(DATA_EXTS) or "data" in parts[:-1]):
        return "delete-data"
    return None


def always_ask_path_problem(rel: str, verb: str, job_name: str | None, main_dir: Path) -> str | None:
    cat = always_ask_category(rel, verb)
    if not cat:
        return None
    lock = load_lock(job_name, main_dir) if job_name else None
    if lock and lock.get("_corrupt"):
        return f"Tripwire: lock file for job '{job_name}' is unreadable or corrupt. Stop and ask a human."
    allowed = set((lock or {}).get("allowed_always_ask") or [])
    if cat in allowed or f"path:{rel}" in allowed:
        return None
    return (
        f"Tripwire: '{rel}' ({cat}) is on the always-ask list and not approved in the locked plan. "
        "Park the job and ask a human."
    )


def delete_glob_problem(token: str, job_name: str | None, main_dir: Path) -> str | None:
    low = token.lower().replace("\\", "/")
    parts = [p for p in low.split("/") if p and p != "."]
    if any(p == "data" for p in parts) or any(fnmatch.fnmatchcase(parts[-1] if parts else "", f"*{ext}") for ext in DATA_EXTS):
        lock = load_lock(job_name, main_dir) if job_name else None
        allowed = set((lock or {}).get("allowed_always_ask") or [])
        if "delete-data" not in allowed:
            return (
                f"Tripwire: deleting '{token}' (delete-data) is on the always-ask list and not approved in the locked plan. "
                "Park the job and ask a human."
            )
    return None


def path_problem(rel: str, verb: str, job_name: str | None, main_dir: Path) -> str | None:
    return locked_check_problem(rel, job_name, main_dir) or always_ask_path_problem(rel, verb, job_name, main_dir)


def positionals(rest: list[str], value_flags: tuple[str, ...] = ()) -> list[str]:
    found, skip, flags_done = [], False, False
    for arg in rest:
        if skip:
            skip = False
        elif flags_done or not arg.startswith("-") or arg == "-":
            found.append(arg)
        elif arg == "--":
            flags_done = True
        elif arg in value_flags:
            skip = True
    return found


def always_ask_command_category(name: str, rest: list[str]) -> str | None:
    if name in ("python", "python3") or re.fullmatch(r"python3\.\d+", name):
        for i, arg in enumerate(rest[:-1]):
            if arg == "-m" and rest[i + 1] == "pip" and "install" in rest[i + 2 :]:
                return "add-ons"
    if name == "uv":
        pos = positionals(rest, ("--directory", "--project", "--python"))
        if pos[:2] in (["pip", "install"], ["tool", "install"]) or pos[:1] == ["add"]:
            return "add-ons"
    if name in ("pip", "pip3", "pipx"):
        pos = positionals(rest, ("--python", "-i", "--index-url"))
        if pos[:1] == ["install"]:
            return "add-ons"
    if name == "poetry":
        pos = positionals(rest, ("-C", "--directory"))
        if pos[:1] == ["add"]:
            return "add-ons"
    if name == "brew":
        pos = positionals(rest, ("-f", "--file"))
        if pos[:1] == ["install"]:
            return "add-ons"
    if name in ("npm", "pnpm", "yarn", "bun"):
        pos = positionals(rest, ("--prefix", "-C", "--cwd", "--registry"))
        if pos[:1] in (["install"], ["i"], ["add"]):
            return "add-ons"
        if name == "npm" and pos[:1] == ["publish"]:
            return "publish-live"
    if name == "cargo":
        pos = positionals(rest, ("--manifest-path",))
        if pos[:1] in (["add"], ["install"]):
            return "add-ons"
        if pos[:1] == ["publish"]:
            return "publish-live"
    if name == "go":
        pos = positionals(rest, ("-C",))
        if pos[:1] in (["get"], ["install"]):
            return "add-ons"
    if name == "gem":
        pos = positionals(rest)
        if pos[:1] == ["install"]:
            return "add-ons"

    if name in ("sqlite3", "psql", "mysql") and any(SQL_WRITE_RE.search(a) for a in rest):
        return "database"
    if (name == "alembic" and "upgrade" in positionals(rest)[:2]) or (name == "prisma" and "migrate" in positionals(rest)[:2]) or (name == "diesel" and "migration" in positionals(rest)[:2]):
        return "database"

    if name == "chmod" and any(SETUID_RE.search(a) for a in rest):
        return "auth"

    if name == "gh":
        pos = positionals(rest, ("-R", "--repo", "-H", "--hostname"))
        if pos[:2] in (["release", "create"], ["release", "upload"]):
            return "publish-live"
    if name == "twine" and positionals(rest)[:1] == ["upload"]:
        return "publish-live"
    if name == "vercel" and "--prod" in rest:
        return "publish-live"
    if name == "terraform" and positionals(rest, ("-chdir",))[:1] == ["apply"]:
        return "publish-live"
    if name in ("fly", "flyctl") and positionals(rest)[:1] == ["deploy"]:
        return "publish-live"
    return None


def command_problem(name: str, rest: list[str], job_name: str | None, main_dir: Path) -> str | None:
    cat = always_ask_command_category(name, rest)
    if not cat:
        return None
    lock = load_lock(job_name, main_dir) if job_name else None
    if lock and lock.get("_corrupt"):
        return f"Tripwire: lock file for job '{job_name}' is unreadable or corrupt. Stop and ask a human."
    allowed = set((lock or {}).get("allowed_always_ask") or [])
    if cat in allowed:
        return None
    return (
        f"Tripwire: '{name}' ({cat}) is on the always-ask list and not approved in the locked plan. "
        "Park the job and ask a human."
    )
