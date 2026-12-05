import fnmatch
import os
import re
import shlex
from pathlib import Path

HERE = Path(__file__).resolve().parent
MAIN = HERE.parent
JOBS = MAIN / ".reins" / "jobs"
NOTES = {"plans", "research", "reviews", "memory"}
PROTECTED = (
    "tripwires", ".claude/settings.json", ".claude/settings.local.json", ".agents/hooks.json",
    ".codex", ".cursor/hooks.json", ".github/hooks", ".opencode/plugins",
)
DEVICES = {"/dev/null", "/dev/stdout", "/dev/stderr", "/dev/tty"}
FREE = [
    Path(os.path.realpath(os.path.expanduser(p)))
    for p in {"/tmp", "/var/folders", os.environ.get("TMPDIR", ""), "~/.claude/projects", "~/.gemini/antigravity"}
    if p
]

DELETERS = {"rm", "rmdir", "unlink", "shred", "srm", "trash"}
WRITERS = {"cp", "mv", "ln", "install", "rsync", "touch", "mkdir", "truncate", "tee", "chmod", "chown", "chgrp"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish"}
WRAPPERS = {"command", "nohup", "time", "nice", "exec", "builtin", "caffeinate"}
GIT_READ_ONLY = {
    "status", "log", "diff", "show", "fetch", "rev-parse", "ls-files", "blame", "grep", "describe",
    "shortlog", "reflog", "cat-file", "ls-tree", "merge-base", "help", "version", "check-ignore",
}
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")
HEREDOC = re.compile(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?")


def load_secret_patterns():
    names, exceptions, folders = [], [], []
    for line in (HERE / "secrets.txt").read_text().split():
        if line.startswith("!"):
            exceptions.append(line[1:])
        elif line.endswith("/"):
            folders.append(line[:-1])
        else:
            names.append(line)
    return names, exceptions, folders


SECRET_NAMES, SECRET_EXCEPTIONS, SECRET_FOLDERS = load_secret_patterns()


def is_secret(token):
    parts = [p for p in token.replace("\\", "/").split("/") if p]
    if not parts:
        return False
    if any(part in SECRET_FOLDERS for part in parts):
        return True
    name = parts[-1]
    if any(fnmatch.fnmatchcase(name, e) for e in SECRET_EXCEPTIONS):
        return False
    return any(fnmatch.fnmatchcase(name, n) for n in SECRET_NAMES)


def inside(path, root):
    return path == root or root in path.parents


def job_root(path):
    if path is None or not inside(path, JOBS) or path == JOBS:
        return None
    return JOBS / path.relative_to(JOBS).parts[0]


def in_main_copy(path):
    return path is not None and inside(path, MAIN) and not inside(path, JOBS)


def resolve(token, cwd):
    if any(c in token for c in "$`"):
        return None
    text = os.path.expanduser(token)
    if not os.path.isabs(text):
        if cwd is None:
            return None
        text = os.path.join(cwd, text)
    for i, c in enumerate(text):
        if c in "*?[":
            text = os.path.dirname(text[:i]) or "/"
            break
    return Path(os.path.realpath(text))


def read_blocked(token):
    return (
        f"Tripwire: reading secrets is blocked: {token}. "
        "Keys live in the system keychain. If the job needs one, stop and ask a human."
    )


def check_change(path, cwd, verb, hands_on):
    if path is None:
        return "Tripwire: can't tell which files this touches. Write the full path out, with no variables."
    if str(path) in DEVICES or any(inside(path, f) for f in FREE):
        return None
    job = job_root(path)
    root = job or (MAIN if inside(path, MAIN) else None)
    if root is None:
        return f"Tripwire: {verb} outside the workshop is blocked: {path}"
    rel = path.relative_to(root).as_posix()
    if not hands_on and any(rel == p or rel.startswith(p + "/") for p in PROTECTED):
        return f"Tripwire: tripwires and hook settings are changed by a human only: {rel}"
    if job:
        if job_root(cwd) in (None, job):
            return None
        return f"Tripwire: {verb} outside your own job copy is blocked: {path}"
    if hands_on:
        return None
    if verb == "deleting":
        return f"Tripwire: deleting in the main copy is blocked: {rel}. Delete only inside your job copy."
    parts = rel.split("/")
    if parts[0] in NOTES and len(parts) > 1:
        return None
    return (
        f"Tripwire: {verb} in the main copy is blocked: {rel}. "
        "Make a job copy (git worktree add .reins/jobs/<job> -b job/<job>) and work there. "
        "Notes may go in plans/, research/, reviews/ or memory/."
    )


def strip_heredocs(command):
    kept, end = [], None
    for line in command.split("\n"):
        if end is not None:
            if line.strip() == end:
                end = None
            continue
        kept.append(line)
        found = HEREDOC.search(line)
        if found:
            end = found.group(1)
    return "\n".join(kept)


def segments(command):
    text = strip_heredocs(command).replace("`", " ; ").replace("\n", " ; ")
    lexer = shlex.shlex(text, posix=True, punctuation_chars=True)
    lexer.whitespace_split = True
    segment = []
    for token in lexer:
        if token and set(token) <= set("();|&"):
            if segment:
                yield segment
            segment = []
        else:
            segment.append(token)
    if segment:
        yield segment


def split_redirects(segment):
    args, writes, reads = [], [], []
    i = 0
    while i < len(segment):
        token = segment[i]
        following = segment[i + 1] if i + 1 < len(segment) else None
        if token and set(token) <= set("<>&|") and ">" in token:
            if args and args[-1].isdigit():
                args.pop()
            if not token.endswith("&") and following is not None:
                writes.append(following)
            i += 2
        elif token in ("<<", "<<-", "<<<", "<&"):
            i += 2
        elif token == "<":
            if following is not None:
                reads.append(following)
            i += 2
        else:
            args.append(token)
            i += 1
    return args, writes, reads


def operands(args, value_flags=()):
    found, skip, flags_done = [], False, False
    for arg in args:
        if skip:
            skip = False
        elif flags_done or not arg.startswith("-") or arg == "-":
            found.append(arg)
        elif arg == "--":
            flags_done = True
        elif arg in value_flags:
            skip = True
    return found


def first_problem(checks):
    for problem in checks:
        if problem:
            return problem
    return None


def check_git(args, cwd, hands_on):
    i = 0
    while i < len(args) and args[i].startswith("-"):
        if args[i] == "-C" and i + 1 < len(args):
            cwd = resolve(args[i + 1], cwd)
            i += 2
        elif args[i] in ("-c", "--git-dir", "--work-tree", "--namespace"):
            i += 2
        else:
            i += 1
    sub = args[i] if i < len(args) else ""
    rest = args[i + 1:]
    if sub == "push" and not hands_on:
        if any(a.startswith(("-f", "--force", "--mirror", "--delete")) or a == "-d" for a in rest):
            return "Tripwire: force pushes and remote deletes need a human."
        if any(a.split(":")[-1].lstrip("+") in ("main", "master") for a in operands(rest)):
            return "Tripwire: pushing to main needs a human."
    if sub == "clean":
        return check_change(cwd, cwd, "deleting", hands_on)
    if hands_on or not in_main_copy(cwd):
        return None
    if cwd is None:
        return "Tripwire: can't tell which copy this git command runs in. Use a plain folder path."
    if sub in GIT_READ_ONLY or sub == "":
        return None
    if sub == "worktree" and rest[:1] in (["add"], ["list"]):
        return None
    if sub == "branch" and not any(a in ("-d", "-D", "-m", "-M", "-c", "-C", "-f", "--delete", "--move", "--force") for a in rest):
        return None
    if sub == "remote" and rest in ([], ["-v"]):
        return None
    if sub == "stash" and rest[:1] in (["list"], ["show"]):
        return None
    return (
        f"Tripwire: git {sub} changes the main copy. "
        "Do it in your job copy (.reins/jobs/<job>), or stop and ask a human."
    )


def check_command(name, rest, cwd, hands_on, depth):
    def changes(paths, verb):
        return first_problem(check_change(resolve(p, cwd), cwd, verb, hands_on) for p in paths)

    if name in WRAPPERS:
        return check_command(os.path.basename(rest[0]), rest[1:], cwd, hands_on, depth) if rest else None
    if name in ("sudo", "su", "doas"):
        return "Tripwire: sudo needs a human."
    if name == "printenv":
        return "Tripwire: printing the environment can show secrets."
    if name == "env":
        left = [a for a in operands(rest, ("-u", "-S", "-P")) if not ASSIGNMENT.match(a)]
        if not left:
            return "Tripwire: printing the environment can show secrets."
        return check_command(os.path.basename(left[0]), left[1:], cwd, hands_on, depth)
    if name in SHELLS or name == "eval":
        script = None
        if name == "eval":
            script = " ".join(rest)
        else:
            for i, arg in enumerate(rest[:-1]):
                if arg.startswith("-") and not arg.startswith("--") and "c" in arg:
                    script = rest[i + 1]
                    break
        return check_shell(script, cwd, hands_on, depth + 1) if script else None
    if name in DELETERS:
        return changes(operands(rest), "deleting")
    if name == "find":
        roots = []
        for arg in rest:
            if arg.startswith("-") or arg in ("(", "!"):
                break
            roots.append(arg)
        runs_deleter = any(
            a in ("-exec", "-execdir", "-ok") and i + 1 < len(rest) and os.path.basename(rest[i + 1]) in DELETERS
            for i, a in enumerate(rest)
        )
        if "-delete" in rest or runs_deleter:
            return changes(roots or ["."], "deleting")
        return None
    if name == "xargs":
        inner = operands(rest, ("-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a"))
        if inner and os.path.basename(inner[0]) in DELETERS | WRITERS | {"sed", "perl"}:
            return "Tripwire: can't check which files xargs will change. List the files directly."
        return None
    if name in ("cp", "ln", "install", "rsync"):
        if "-t" in rest and rest.index("-t") + 1 < len(rest):
            return changes([rest[rest.index("-t") + 1]], "writing")
        files = operands(rest)
        return changes(files[-1:], "writing") if len(files) >= 2 else None
    if name == "mv":
        files = operands(rest)
        if len(files) < 2:
            return None
        return changes(files[:-1], "moving") or changes(files[-1:], "writing")
    if name in ("touch", "mkdir", "tee"):
        return changes(operands(rest, ("-m", "-r", "-t", "-d")), "writing")
    if name == "truncate":
        return changes(operands(rest, ("-s", "-r")), "writing")
    if name in ("chmod", "chown", "chgrp"):
        return changes(operands(rest)[1:], "writing")
    if name in ("sed", "gsed", "perl"):
        in_place = any(a.startswith("-i") or (name == "perl" and a.startswith("-") and "i" in a[1:]) for a in rest)
        if in_place and cwd is not None:
            return changes([a for a in operands(rest) if a and os.path.isfile(os.path.join(cwd, a))], "writing")
        return None
    if name == "dd":
        return changes([a[3:] for a in rest if a.startswith("of=")], "writing")
    if name in ("curl", "wget"):
        flags = ("-o", "--output") if name == "curl" else ("-O", "--output-document")
        targets = [rest[i + 1] for i, a in enumerate(rest[:-1]) if a in flags]
        return changes(targets, "writing")
    if name == "git":
        return check_git(rest, cwd, hands_on)
    return None


def check_shell(command, cwd, hands_on, depth=0):
    if depth > 3:
        return "Tripwire: this command nests too deep to check. Write it more simply."
    try:
        parsed = list(segments(command))
    except ValueError:
        return "Tripwire: can't read this command (unclosed quotes). Write it more simply."
    for segment in parsed:
        args, writes, reads = split_redirects(segment)
        secret = next((t for t in args + writes + reads if is_secret(t)), None)
        if secret:
            return read_blocked(secret)
        problem = first_problem(check_change(resolve(w, cwd), cwd, "writing", hands_on) for w in writes)
        if problem:
            return problem
        while args and ASSIGNMENT.match(args[0]):
            args.pop(0)
        if not args:
            continue
        name, rest = os.path.basename(args[0]), args[1:]
        if name == "cd":
            target = rest[0] if rest else "~"
            cwd = None if target == "-" else resolve(target, cwd)
            continue
        problem = check_command(name, rest, cwd, hands_on, depth)
        if problem:
            return problem
    return None


def check(actions, cwd, env=None):
    env = os.environ if env is None else env
    hands_on = env.get("REINS_HANDS_ON") == "1"
    here = Path(os.path.realpath(cwd)) if cwd else None
    for kind, value in actions:
        if kind == "read":
            problem = read_blocked(value) if is_secret(value) else None
        elif kind == "write":
            problem = check_change(resolve(value, here), here, "writing", hands_on)
        elif kind == "delete":
            problem = check_change(resolve(value, here), here, "deleting", hands_on)
        elif kind == "shell":
            problem = check_shell(value, here, hands_on)
        else:
            problem = None
        if problem:
            return problem
    return None
