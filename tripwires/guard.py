import fnmatch
import glob
import os
import re
import shlex
from dataclasses import dataclass, replace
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
    for p in {
        "/tmp", "/var/folders", os.environ.get("TMPDIR", ""),
        "~/.claude/projects", "~/.gemini/antigravity", "~/.gemini/antigravity-cli",
    }
    if p
]

DELETERS = {"rm", "rmdir", "unlink", "shred", "srm", "trash"}
WRITERS = {"cp", "mv", "ln", "install", "rsync", "touch", "mkdir", "truncate", "tee", "chmod", "chown", "chgrp", "dd"}
SHELLS = {"bash", "sh", "zsh", "dash", "ksh", "fish"}
INTERPRETERS = {"python", "python3", "node", "perl", "ruby", "php", "deno", "bun", "osascript", "lua"}
CODE_FLAGS = {"-c", "-e", "-E", "-r", "--eval", "-p", "--print", "-pe", "-ne", "-pie", "-lne", "-lpe"}
SEARCHERS = {"grep", "egrep", "fgrep", "rg", "ag", "ack", "rgrep"}
NAMES_ONLY = {
    "ls", "du", "stat", "file", "test", "[", "echo", "printf", "mkdir", "touch", "wc", "basename", "dirname",
    "realpath", "readlink", "which", "type", "rm", "rmdir", "unlink", "trash", "tree", "exa", "eza", "fd",
}
WRAPPER_VALUE_FLAGS = {
    "nice": {"-n", "--adjustment"},
    "timeout": {"-s", "-k", "--signal", "--kill-after"},
    "gtimeout": {"-s", "-k", "--signal", "--kill-after"},
    "caffeinate": {"-t", "-w"},
    "stdbuf": {"-i", "-o", "-e"},
    "exec": {"-a"},
    "watch": {"-n", "--interval"},
    "ionice": {"-c", "-n", "-p"},
    "command": set(),
    "nohup": set(),
    "time": set(),
    "builtin": set(),
}
WRAPPERS_WITH_DURATION = {"timeout", "gtimeout"}
GIT_READ_ONLY = {
    "status", "log", "diff", "show", "fetch", "rev-parse", "ls-files", "blame", "grep", "describe",
    "shortlog", "reflog", "cat-file", "ls-tree", "merge-base", "help", "version", "check-ignore",
    "rev-list", "ls-remote", "for-each-ref", "show-ref", "name-rev", "count-objects", "cherry",
    "whatchanged", "range-diff", "var", "show-branch", "verify-commit", "verify-tag", "check-attr",
}
GIT_PATH_WRITERS = {"checkout", "restore", "rm", "mv"}
WRITE_CODE = re.compile(
    r"open\s*\([^)]*,\s*(mode\s*=\s*)?['\"][rbt]*[wax+]|open\s*\([^)]*['\"]\+?>|\.write|write_text|write_bytes"
    r"|unlink|rmtree|rmdir|rename|os\.replace|os\.remove|truncate|mkdir|makedirs|chmod|chown|symlink"
    r"|system\s*\(|subprocess|popen|spawn|exec(Sync|File)?\s*\(|shutil|copyfile|\.touch\s*\(|rmSync|appendFile",
    re.I,
)
HEREDOC = re.compile(r"<<-?[ \t]*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
HEREDOC_TOKEN = "__reins_heredoc_"
ASSIGNMENT = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*=")


@dataclass
class Context:
    cwd: Path | None
    owner: Path | None
    hands_on: bool
    depth: int = 0


def load_secret_patterns():
    patterns, exceptions = [], []
    for line in (HERE / "secrets.txt").read_text().split():
        (exceptions if line.startswith("!") else patterns).append(line.lstrip("!"))
    return patterns, exceptions


SECRET_PATTERNS, SECRET_EXCEPTIONS = load_secret_patterns()
SECRET_SAMPLES = [p.rstrip("/").split("/")[-1].replace("*", "x") for p in SECRET_PATTERNS]


def matches_pattern(parts, pattern):
    if pattern.endswith("/"):
        folder = pattern[:-1].split("/")
        return any(parts[i:i + len(folder)] == folder for i in range(len(parts) - len(folder) + 1))
    segments = pattern.split("/")
    if len(parts) < len(segments):
        return False
    return all(fnmatch.fnmatchcase(p, s) for p, s in zip(parts[-len(segments):], segments))


def is_secret(token):
    parts = [p for p in token.replace("\\", "/").split("/") if p and p != "."]
    if not parts:
        return False
    folders = [p for p in SECRET_PATTERNS if p.endswith("/")]
    if any(matches_pattern(parts, f) for f in folders):
        return True
    if any(fnmatch.fnmatchcase(parts[-1], e) for e in SECRET_EXCEPTIONS):
        return False
    return any(matches_pattern(parts, p) for p in SECRET_PATTERNS if not p.endswith("/"))


def has_glob(token):
    return any(c in token for c in "*?[")


def glob_hits_secret(token, cwd, samples=True):
    if cwd is not None and "$" not in token:
        pattern = os.path.expanduser(token)
        pattern = pattern if os.path.isabs(pattern) else os.path.join(cwd, pattern)
        for hit in glob.iglob(pattern):
            if is_secret(hit):
                return True
    if not samples:
        return False
    name = token.rstrip("/").split("/")[-1]
    for sample in SECRET_SAMPLES:
        if sample.startswith(".") and not name.startswith("."):
            continue
        if fnmatch.fnmatchcase(sample, name) and not any(fnmatch.fnmatchcase(sample, e) for e in SECRET_EXCEPTIONS):
            return True
    return False


def reads_secret(token, cwd, samples=True):
    return is_secret(token) or (has_glob(token) and glob_hits_secret(token, cwd, samples))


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


def check_change(path, verb, ctx):
    if path is None:
        return "Tripwire: can't tell which files this touches. Write the full path out, with no variables."
    if str(path) in DEVICES:
        return None
    job = job_root(path)
    root = job or (MAIN if inside(path, MAIN) else None)
    if root is None:
        if any(inside(path, f) for f in FREE):
            return None
        return f"Tripwire: {verb} outside the workshop is blocked: {path}"
    rel = path.relative_to(root).as_posix()
    if not ctx.hands_on and any(rel == p or rel.startswith(p + "/") for p in PROTECTED):
        return f"Tripwire: tripwires and hook settings are changed by a human only: {rel}"
    if job:
        if ctx.owner == job or (ctx.owner is None and verb == "writing"):
            return None
        if ctx.owner is None:
            return f"Tripwire: deleting in a job copy is done from inside that job copy: {path}"
        return f"Tripwire: {verb} outside your own job copy is blocked: {path}"
    if ctx.hands_on:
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


def changes(paths, verb, ctx):
    return first_problem(check_change(resolve(p, ctx.cwd), verb, ctx) for p in paths)


def split_heredocs(command):
    out, bodies, pending = [], [], []
    i, quote, n = 0, None, len(command)
    while i < n:
        c = command[i]
        if quote:
            out.append(c)
            if c == quote:
                quote = None
            elif c == "\\" and quote == '"' and i + 1 < n:
                out.append(command[i + 1])
                i += 1
            i += 1
            continue
        if c in "'\"":
            quote = c
        elif c == "\\" and i + 1 < n:
            out.append(command[i:i + 2])
            i += 2
            continue
        elif command.startswith("<<", i) and not command.startswith("<<<", i):
            found = HEREDOC.match(command, i)
            if found:
                out.append(f" << {HEREDOC_TOKEN}{len(bodies) + len(pending)} ")
                pending.append(found.group(2))
                i = found.end()
                continue
        elif c == "\n" and pending:
            out.append("\n")
            i += 1
            for end in pending:
                body = []
                while i < n:
                    j = command.find("\n", i)
                    j = n if j == -1 else j
                    line, i = command[i:j], j + 1
                    if line.strip() == end:
                        break
                    body.append(line)
                bodies.append("\n".join(body))
            pending = []
            continue
        out.append(c)
        i += 1
    return "".join(out), bodies


def segments(text):
    lexer = shlex.shlex(text.replace("`", " ; ").replace("\n", " ; "), posix=True, punctuation_chars=True)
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


def split_redirects(segment, bodies):
    args, writes, reads, stdin = [], [], [], []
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
        elif token in ("<<", "<<-"):
            if following and following.startswith(HEREDOC_TOKEN):
                stdin.append(bodies[int(following[len(HEREDOC_TOKEN):])])
            i += 2
        elif token in ("<<<", "<&"):
            i += 2
        elif token == "<":
            if following is not None:
                reads.append(following)
            i += 2
        else:
            args.append(token)
            i += 1
    return args, writes, reads, stdin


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


def unwrap(name, rest):
    value_flags = WRAPPER_VALUE_FLAGS[name]
    i = 0
    while i < len(rest) and rest[i].startswith("-"):
        if rest[i] == "--":
            i += 1
            break
        i += 2 if rest[i] in value_flags else 1
    if name in WRAPPERS_WITH_DURATION and i < len(rest):
        i += 1
    return rest[i:]


def git_paths_for(sub, rest):
    if sub == "checkout" and "--" not in rest:
        return operands(rest)[1:]
    return operands(rest, ("-s", "--source", "-b", "-B"))


def check_git(args, ctx):
    cwd = ctx.cwd
    i = 0
    while i < len(args) and args[i].startswith("-"):
        if args[i].startswith(("--git-dir", "--work-tree")) and not ctx.hands_on:
            return "Tripwire: git with --git-dir or --work-tree can reach another copy. Stop and ask a human."
        if args[i] == "-C" and i + 1 < len(args):
            cwd = resolve(args[i + 1], cwd)
            i += 2
        elif args[i] in ("-c", "--namespace"):
            i += 2
        else:
            i += 1
    ctx = replace(ctx, cwd=cwd)
    sub = args[i] if i < len(args) else ""
    rest = args[i + 1:]
    if sub == "push" and not ctx.hands_on:
        if any(a.startswith(("-f", "--force", "--mirror", "--delete")) or a == "-d" for a in rest):
            return "Tripwire: force pushes and remote deletes need a human."
        if any(a.split(":")[-1].lstrip("+") in ("main", "master") for a in operands(rest)):
            return "Tripwire: pushing to main needs a human."
    if sub == "clean":
        return check_change(cwd, "deleting", ctx)
    if sub == "worktree" and rest[:1] in (["remove"], ["move"]):
        targets = operands(rest[1:])
        return changes(targets[:1], "deleting", ctx) or changes(targets[1:], "writing", ctx)
    if sub in GIT_PATH_WRITERS and cwd is not None:
        problem = changes(git_paths_for(sub, rest), "writing", ctx)
        if problem:
            return problem
    if ctx.hands_on or git_reads_only(sub, rest):
        return None
    if cwd is None:
        return "Tripwire: can't tell which copy this git command runs in. Use a plain folder path."
    if not in_main_copy(cwd):
        return None
    return (
        f"Tripwire: git {sub} changes the main copy. "
        "Do it in your job copy (.reins/jobs/<job>), or stop and ask a human."
    )


def git_reads_only(sub, rest):
    if sub in GIT_READ_ONLY or sub == "":
        return True
    if sub == "worktree":
        return rest[:1] in (["add"], ["list"], ["prune"])
    if sub == "branch":
        return not any(a in ("-d", "-D", "-m", "-M", "-c", "-C", "-f", "--delete", "--move", "--force") for a in rest)
    if sub == "remote":
        return rest in ([], ["-v"]) or rest[:1] in (["get-url"], ["show"])
    if sub == "tag":
        return rest == [] or rest[:1] in (["-l"], ["--list"], ["-n"])
    if sub == "config":
        reading = {"--get", "--get-all", "--get-regexp", "--list", "-l", "--show-origin"}
        return any(a in reading for a in rest) or len(operands(rest, ("--file", "-f"))) == 1
    if sub == "stash":
        return rest[:1] in (["list"], ["show"])
    return False


def code_of(name, rest):
    for i, arg in enumerate(rest):
        if arg in CODE_FLAGS and i + 1 < len(rest):
            return rest[i + 1]
        if not arg.startswith("-"):
            return None
    return None


def check_code(code, ctx):
    if ctx.hands_on or not WRITE_CODE.search(code):
        return None
    reaches_main = str(MAIN) in code and str(JOBS) not in code
    if ctx.cwd is not None and not in_main_copy(ctx.cwd) and not reaches_main and ".." not in code:
        return None
    return (
        "Tripwire: code that changes files can't run on the main copy. "
        "Run it inside your job copy, or write notes with a plain file write."
    )


def search_pattern_index(rest):
    if any(a in ("-e", "-f", "--regexp", "--file") or a.startswith(("--regexp=", "--file=")) for a in rest):
        return None
    return next((i for i, arg in enumerate(rest) if not arg.startswith("-")), None)


def check_search(name, rest, ctx):
    recursive = name == "rgrep" or any(
        a in ("-r", "-R", "--recursive", "--dereference-recursive") or (a.startswith("-") and not a.startswith("--") and ("r" in a[1:] or "R" in a[1:]))
        for a in rest
    )
    if name in ("grep", "egrep", "fgrep", "rgrep") and recursive:
        return "Tripwire: grep -r can read secret files. Use rg or git grep, which skip them."
    if name in ("rg", "ag") and any(a in ("--hidden", "--no-ignore", "-u", "-uu", "-uuu", "--unrestricted", "-.") for a in rest):
        return "Tripwire: searching hidden and ignored files can read secrets. Search without --hidden or -u."
    return None


def check_find(rest, ctx):
    roots = []
    for arg in rest:
        if arg.startswith("-") or arg in ("(", "!"):
            break
        roots.append(arg)
    roots = roots or ["."]
    if "-delete" in rest:
        return changes(roots, "deleting", ctx)
    for i, arg in enumerate(rest):
        if arg in ("-exec", "-execdir", "-ok", "-okdir") and i + 1 < len(rest):
            program = os.path.basename(rest[i + 1])
            if program in DELETERS:
                return changes(roots, "deleting", ctx)
            if program in WRITERS | SHELLS | INTERPRETERS | {"sed", "gsed", "xargs", "env", "git"}:
                return changes(roots, "writing", ctx)
            if any(reads_secret(a, ctx.cwd) for a in rest):
                return read_blocked(next(a for a in rest if reads_secret(a, ctx.cwd)))
    return None


def check_archive(name, rest, ctx):
    if name == "unzip":
        if "-d" in rest and rest.index("-d") + 1 < len(rest):
            return changes([rest[rest.index("-d") + 1]], "writing", ctx)
        return check_change(ctx.cwd, "writing", ctx)
    mode = (rest[0] if rest and not rest[0].startswith("-") else "") + "".join(a for a in rest if a.startswith("-") and not a.startswith("--"))
    target = None
    for i, arg in enumerate(rest[:-1]):
        if arg in ("-C", "--directory"):
            target = rest[i + 1]
    if "x" in mode or "--extract" in rest or "--get" in rest:
        return changes([target], "writing", ctx) if target else check_change(ctx.cwd, "writing", ctx)
    if any(m in mode for m in "cru"):
        files = [rest[i + 1] for i, a in enumerate(rest[:-1]) if a == "-f" or (a.startswith("-") and not a.startswith("--") and a.endswith("f"))]
        if not files and rest and not rest[0].startswith("-") and "f" in rest[0] and len(rest) > 1:
            files = [rest[1]]
        return changes(files, "writing", ctx)
    return None


def check_command(name, rest, ctx, stdin):
    if name in WRAPPER_VALUE_FLAGS:
        inner = unwrap(name, rest)
        return check_command(os.path.basename(inner[0]), inner[1:], ctx, stdin) if inner else None
    if name in ("sudo", "su", "doas"):
        return "Tripwire: sudo needs a human."
    if name == "printenv":
        return "Tripwire: printing the environment can show secrets."
    if name == "env":
        left = [a for a in operands(rest, ("-u", "-S", "-P")) if not ASSIGNMENT.match(a)]
        if not left:
            return "Tripwire: printing the environment can show secrets."
        return check_command(os.path.basename(left[0]), left[1:], ctx, stdin)
    if name in SHELLS or name in ("eval", "source", "."):
        script = None
        if name == "eval":
            script = " ".join(rest)
        else:
            for i, arg in enumerate(rest[:-1]):
                if arg.startswith("-") and not arg.startswith("--") and "c" in arg:
                    script = rest[i + 1]
                    break
        if script is None and name in SHELLS and not operands(rest):
            script = "\n".join(stdin) or None
        return check_shell(script, replace(ctx, depth=ctx.depth + 1)) if script else None
    if name in INTERPRETERS or re.fullmatch(r"python3(\.\d+)?", name):
        code = code_of(name, rest)
        if code is None and (not operands(rest) or operands(rest) == ["-"]):
            code = "\n".join(stdin) or None
        return check_code(code, ctx) if code else None
    if name in DELETERS:
        return changes(operands(rest), "deleting", ctx)
    if name == "find":
        return check_find(rest, ctx)
    if name in SEARCHERS:
        return check_search(name, rest, ctx)
    if name == "xargs":
        inner = operands(rest, ("-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a"))
        if inner and os.path.basename(inner[0]) in DELETERS | WRITERS | SHELLS | INTERPRETERS | {"sed", "gsed", "git"}:
            return "Tripwire: can't check which files xargs will change. List the files directly."
        return None
    if name in ("tar", "bsdtar", "gtar", "unzip"):
        return check_archive(name, rest, ctx)
    if name in ("cp", "ln", "install", "rsync"):
        if "-t" in rest and rest.index("-t") + 1 < len(rest):
            return changes([rest[rest.index("-t") + 1]], "writing", ctx)
        files = operands(rest)
        return changes(files[-1:], "writing", ctx) if len(files) >= 2 else None
    if name == "mv":
        files = operands(rest)
        if len(files) < 2:
            return None
        return changes(files[:-1], "moving", ctx) or changes(files[-1:], "writing", ctx)
    if name in ("touch", "mkdir", "tee"):
        return changes(operands(rest, ("-m", "-r", "-t", "-d")), "writing", ctx)
    if name == "truncate":
        return changes(operands(rest, ("-s", "-r")), "writing", ctx)
    if name in ("chmod", "chown", "chgrp"):
        return changes(operands(rest)[1:], "writing", ctx)
    if name in ("sed", "gsed"):
        in_place = any(a.startswith("--in-place") or (a.startswith("-") and not a.startswith("--") and "i" in a[1:]) for a in rest)
        if not in_place:
            return None
        files = operands(rest, ("-e", "-f", "--expression", "--file"))
        if files[:1] == [""]:
            files = files[1:]
        if not any(a in ("-e", "-f", "--expression", "--file") for a in rest):
            files = files[1:]
        return changes(files, "writing", ctx)
    if name == "dd":
        return changes([a[3:] for a in rest if a.startswith("of=")], "writing", ctx)
    if name in ("curl", "wget"):
        flags = ("-o", "--output") if name == "curl" else ("-O", "--output-document")
        targets = [rest[i + 1] for i, a in enumerate(rest[:-1]) if a in flags]
        return changes(targets, "writing", ctx)
    if name == "git":
        return check_git(rest, ctx)
    return None


def secret_in(name, rest, writes, reads, ctx):
    if name in NAMES_ONLY or name == "find":
        candidates = reads
    else:
        skip = search_pattern_index(rest) if name in SEARCHERS else None
        candidates = [a for i, a in enumerate(rest) if i != skip] + [name] + reads
    return next((t for t in candidates if reads_secret(t, ctx.cwd)), None)


def check_shell(command, ctx):
    if ctx.depth > 3:
        return "Tripwire: this command nests too deep to check. Write it more simply."
    ctx = replace(ctx)
    stack = []
    try:
        text, bodies = split_heredocs(command)
        parsed = list(segments(text))
    except ValueError:
        return "Tripwire: can't read this command (unclosed quotes). Write it more simply."
    for segment in parsed:
        args, writes, reads, stdin = split_redirects(segment, bodies)
        problem = first_problem(check_change(resolve(w, ctx.cwd), "writing", ctx) for w in writes)
        if problem:
            return problem
        while args and ASSIGNMENT.match(args[0]):
            args.pop(0)
        if not args:
            continue
        name, rest = os.path.basename(args[0]), args[1:]
        secret = secret_in(name, rest, writes, reads, ctx)
        if secret:
            return read_blocked(secret)
        if name in ("cd", "pushd"):
            if name == "pushd":
                stack.append(ctx.cwd)
            target = operands(rest)[0] if operands(rest) else "~"
            ctx.cwd = None if target == "-" else resolve(target, ctx.cwd)
            continue
        if name == "popd":
            ctx.cwd = stack.pop() if stack else None
            continue
        problem = check_command(name, rest, ctx, stdin)
        if problem:
            return problem
    return None


def check(actions, cwd, env=None):
    env = os.environ if env is None else env
    here = Path(os.path.realpath(cwd)) if cwd else None
    ctx = Context(cwd=here, owner=job_root(here), hands_on=env.get("REINS_HANDS_ON") == "1")
    for kind, value in actions:
        if kind == "read":
            problem = read_blocked(value) if value and reads_secret(value, here, samples=False) else None
        elif kind == "write":
            problem = check_change(resolve(value, here), "writing", ctx)
        elif kind == "delete":
            problem = check_change(resolve(value, here), "deleting", ctx)
        elif kind == "shell":
            problem = check_shell(value, ctx)
        else:
            problem = None
        if problem:
            return problem
    return None
