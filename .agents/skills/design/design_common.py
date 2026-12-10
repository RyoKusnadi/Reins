import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
WIDTHS = (390, 1280)
DEFAULT_MAX_DIFF = 0.01
TOKEN_DECL = re.compile(r"--[\w-]+\s*:\s*([^;}]+)[;}]")


class Refused(Exception):
    pass


def global_modules() -> str:
    try:
        res = subprocess.run(["npm", "root", "-g"], capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        raise Refused("npm was not found, so Playwright can't be located. Nothing is installed by this check.")
    root = res.stdout.strip()
    if res.returncode != 0 or not (Path(root) / "playwright").is_dir():
        raise Refused(f"Playwright is not installed under the global node_modules ({root or 'unknown'}). This check never installs anything.")
    return root


def page_url(page: str) -> str:
    if page.startswith(("http://127.0.0.1", "http://localhost")):
        return page
    path = Path(page).resolve()
    if not path.is_file():
        raise Refused(f"mockup not found: {page}")
    return path.as_uri()


def page_dir(page: str) -> Path:
    return Path(page).resolve().parent if not page.startswith("http") else Path.cwd()


def token_colors(token_file: Path) -> list:
    if not token_file.is_file():
        raise Refused(f"no token file at {token_file}. Put the design's colours in a tokens.css next to the mockup, or pass --tokens.")
    values = [m.group(1).strip() for m in TOKEN_DECL.finditer(token_file.read_text(encoding="utf-8"))]
    if not values:
        raise Refused(f"the token file {token_file} declares no --name: value colours")
    return values


def out_dir_for(page: str, given) -> Path:
    if given:
        return Path(given).resolve()
    stem = Path(page).stem if not page.startswith("http") else "page"
    return page_dir(page) / ".design" / stem


def run_audit(page: str, tokens, out_dir: Path, baseline, max_diff: float) -> dict:
    colors = token_colors(Path(tokens) if tokens else page_dir(page) / "tokens.css")
    config = {
        "url": page_url(page),
        "outDir": str(out_dir),
        "widths": list(WIDTHS),
        "tokenColors": colors,
        "baselineDir": str(baseline) if baseline else None,
        "maxDiff": max_diff,
        "globalRoot": global_modules(),
    }
    with tempfile.TemporaryDirectory() as scratch:
        config_path = Path(scratch) / "config.json"
        config_path.write_text(json.dumps(config), encoding="utf-8")
        try:
            res = subprocess.run(["node", str(HERE / "audit.js"), str(config_path)], capture_output=True, text=True, timeout=12)
        except FileNotFoundError:
            raise Refused("node was not found. This check never installs anything.")
        except subprocess.TimeoutExpired:
            raise Refused("the browser took longer than 12 seconds")
    lines = res.stdout.strip().splitlines()
    try:
        report = json.loads(lines[-1])
    except (IndexError, ValueError):
        raise Refused("the audit script gave no report: " + (res.stderr.strip().splitlines() or ["no output"])[-1][:200])
    if report.get("fatal"):
        raise Refused(report["fatal"])
    return report


def say_and_exit(message: str, code: int = 1):
    print(message)
    sys.exit(code)
