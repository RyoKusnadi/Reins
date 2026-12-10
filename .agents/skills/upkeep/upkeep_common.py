import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "after-ship"))
from after_ship_common import Refused, board_jobs, command, find_board, now, number, read_json, resolve_repo, settings, write_json  # noqa: E402,F401

PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.reins.{label}</string>
  <key>ProgramArguments</key>
  <array>{words}</array>
  <key>StartCalendarInterval</key><dict><key>Weekday</key><integer>0</integer><key>Hour</key><integer>3</integer><key>Minute</key><integer>0</integer></dict>
  <key>StandardOutPath</key><string>{repo}/.reins/logs/{label}.log</string>
  <key>StandardErrorPath</key><string>{repo}/.reins/logs/{label}.log</string>
</dict>
</plist>
"""


def xml_text(text: str) -> str:
    return text.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def render_weekly_plist(label: str, repo: Path, words: list[str]) -> str:
    items = "".join(f"<string>{xml_text(w)}</string>" for w in words)
    return PLIST.format(label=label, words=items, repo=xml_text(str(repo)))


def upkeep_section(repo: Path, key: str) -> dict:
    section = settings(repo, "upkeep").get(key)
    return section if isinstance(section, dict) else {}
