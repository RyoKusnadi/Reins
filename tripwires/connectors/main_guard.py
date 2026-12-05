import sys
from pathlib import Path


def main_tripwires(copy):
    marker = copy / ".git"
    if marker.is_file():
        text = marker.read_text().strip()
        if text.startswith("gitdir:"):
            gitdir = Path(text[len("gitdir:"):].strip())
            gitdir = gitdir if gitdir.is_absolute() else (copy / gitdir).resolve()
            if gitdir.parent.name == "worktrees":
                main = gitdir.parent.parent.parent
                if (main / "tripwires" / "guard.py").is_file():
                    return main / "tripwires"
    return copy / "tripwires"


def load():
    sys.dont_write_bytecode = True
    copy = Path(__file__).resolve().parent.parent.parent
    sys.path.insert(0, str(main_tripwires(copy)))
    import guard
    return guard
