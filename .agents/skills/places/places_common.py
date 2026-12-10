import hashlib
import json
import os
import re
import subprocess
import tempfile
from pathlib import Path

HERE = Path(os.path.realpath(__file__)).parent
WORKSHOP = HERE.parents[2]
SANDBOX = HERE.parent / "autopilot" / "sandbox"
RULEBOOKS = ["AGENTS.md", "CLAUDE.md", "GEMINI.md", ".cursorrules", ".cursor/rules", ".github/copilot-instructions.md"]
TRIPWIRE_FILES = [
    "tripwires/",
    ".claude/settings.json",
    ".agents/hooks.json",
    ".cursor/hooks.json",
    ".cursor/rules/",
    ".codex/hooks.json",
    ".github/hooks/reins.json",
    ".opencode/plugins/reins.js",
]
NOTE_DIRS = ["plans", "research", "reviews", "memory"]
NPM_PLACEHOLDER = re.compile(r"no test specified", re.I)
SAFE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def atomic_write(path: Path, data: bytes, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


def inside(root: Path, rel: str) -> Path:
    target = (root / rel).resolve()
    if target != root and root not in target.parents:
        raise ValueError(f"{rel} leaves {root}")
    return target


def exists_or_link(path: Path) -> bool:
    return path.exists() or path.is_symlink()


def read_json(path: Path, default):
    if path.is_symlink() or not path.is_file():
        return default
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return default


def make_targets(project: Path) -> set[str]:
    makefile = project / "Makefile"
    if not makefile.is_file():
        return set()
    text = makefile.read_text(encoding="utf-8", errors="replace")
    return set(re.findall(r"^(test|lint)\s*:", text, re.M))


def python_test_command(project: Path) -> str | None:
    pyproject = project / "pyproject.toml"
    py_text = pyproject.read_text(encoding="utf-8", errors="replace") if pyproject.is_file() else ""
    if "[tool.pytest" in py_text or (project / "pytest.ini").is_file() or (project / "conftest.py").is_file():
        return "python3 -m pytest -q"
    tests = project / "tests"
    if tests.is_dir() and any(tests.glob("test_*.py")):
        return "python3 -m unittest discover -s tests"
    if any(project.glob("test_*.py")):
        return "python3 -m unittest discover"
    return None


def detect(project: Path) -> dict:
    languages: list[str] = []
    test = lint = None
    if (project / "Cargo.toml").is_file():
        languages.append("rust")
        test = test or "cargo test --offline"
        lint = lint or "cargo clippy --offline --quiet -- -D warnings"
    package = read_json(project / "package.json", None)
    if isinstance(package, dict):
        languages.append("javascript")
        scripts = package.get("scripts") if isinstance(package.get("scripts"), dict) else {}
        if isinstance(scripts.get("test"), str) and not NPM_PLACEHOLDER.search(scripts["test"]):
            test = test or "npm test --silent"
        if isinstance(scripts.get("lint"), str):
            lint = lint or "npm run lint --silent"
    if any((project / name).is_file() for name in ("pyproject.toml", "setup.py", "requirements.txt")) or any(project.glob("*.py")) or (project / "tests").is_dir() and any((project / "tests").glob("*.py")):
        languages.append("python")
        test = test or python_test_command(project)
        pyproject = project / "pyproject.toml"
        if (project / "ruff.toml").is_file() or pyproject.is_file() and "[tool.ruff" in pyproject.read_text(encoding="utf-8", errors="replace"):
            lint = lint or "ruff check ."
    if (project / "go.mod").is_file():
        languages.append("go")
        test = test or "go test ./..."
        lint = lint or "go vet ./..."
    if (project / "Gemfile").is_file():
        languages.append("ruby")
    targets = make_targets(project)
    if "test" in targets:
        test = "make test"
    if "lint" in targets:
        lint = "make lint"
    rulebooks = [name for name in RULEBOOKS if exists_or_link(project / name)]
    return {"languages": languages, "test": test, "lint": lint, "rulebooks": rulebooks}


def git_head(repo: Path) -> str | None:
    try:
        res = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    head = res.stdout.strip()
    return head if res.returncode == 0 and re.fullmatch(r"[0-9a-f]{40,64}", head) else None
