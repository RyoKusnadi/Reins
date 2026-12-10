"""Shared helpers for posting/preview and posting/send."""
import json
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(os.path.realpath(__file__)).parent
SKILLS_REPO = HERE.parents[2]
TARGET_RE = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9._-]{0,31}$")
HASH_RE = re.compile(r"^[0-9a-f]{64}$")


def fail(message):
    print(message)
    sys.exit(1)


def main_dir():
    if os.environ.get("REINS_MAIN"):
        return Path(os.path.realpath(os.environ["REINS_MAIN"]))
    res = subprocess.run(["git", "-C", str(Path.cwd()), "rev-parse", "--path-format=absolute", "--git-common-dir"], capture_output=True, text=True)
    if res.returncode == 0 and res.stdout.strip():
        return Path(os.path.realpath(res.stdout.strip())).parent
    return Path.cwd()


def posts_dir(main):
    return main / ".reins" / "state" / "posts"


def target_command(main, target):
    path = main / ".reins" / "settings.json"
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        command = data["posting"]["targets"][target]["command"]
    except (OSError, ValueError, KeyError, TypeError):
        fail(f"posting: no target '{target}' with a command in .reins/settings.json")
    if not isinstance(command, list) or not command or not all(isinstance(w, str) and w for w in command):
        fail(f"posting: target '{target}' command must be a list of words")
    return command


VIDEO_SUFFIXES = {".mp4", ".mov", ".m4v", ".webm", ".mkv"}


def has_video_magic(head):
    return head[:4] == b"\x1a\x45\xdf\xa3" or head[4:8] in (b"ftyp", b"moov", b"mdat", b"wide", b"free", b"skip")


def is_video(path):
    path = Path(path)
    resolved = Path(os.path.realpath(path))
    if "videos" in resolved.parts or resolved.suffix.lower() in VIDEO_SUFFIXES or path.suffix.lower() in VIDEO_SUFFIXES:
        return True
    try:
        with resolved.open("rb") as fh:
            return has_video_magic(fh.read(16))
    except OSError:
        return False


def scan_clean(text):
    res = subprocess.run([str(HERE.parent / "secrets" / "secret-scan"), "--repo", str(SKILLS_REPO), "--text-stdin"], input=text.encode("utf-8", "surrogateescape"), capture_output=True)
    return res.returncode == 0
