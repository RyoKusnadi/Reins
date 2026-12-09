import fnmatch
import glob
import os
import re
import shlex
import subprocess
import sys
from dataclasses import dataclass, replace
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
import locks  # noqa: E402
MAIN = HERE.parent
JOBS = MAIN / ".reins" / "jobs"
NOTES = {"plans", "research", "reviews", "memory", "harness-map"}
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
WRITERS = {"cp", "mv", "ln", "install", "rsync", "touch", "mkdir", "truncate", "tee", "chmod", "chown", "chgrp", "dd", "ditto", "patch"}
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
    "arch": {"-arch", "-e", "-d"},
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
    r"open\s*\(.*?,\s*(mode\s*=\s*)?['\"][rbt]*[wax+]|(?<!sys\.stdout)(?<!sys\.stderr)\.write\b|write_text|write_bytes"
    r"|writeFile|appendFile|\bunlink|rmtree|rmdir|\brename|os\.replace|\bremove\s*\(|truncate|mkdir|makedirs|chmod|chown"
    r"|symlink|\blink\s*\(|system\s*\(|subprocess|popen|spawn|exec(Sync|File)?\s*\(|shutil|copy(file|tree|2)?\s*\("
    r"|cpSync|copyFile|\.touch\s*\(|rmSync|\brm\s*\(|__import__|importlib|\beval\s*\(|File\.(write|delete|open)|FileUtils",
    re.I,
)
REACHES_OUT = re.compile(r"expanduser|environ|getenv|\bHOME\b|homedir|chdir|process\.env|['\"]~|\bENV\[")
ENV_DUMP = re.compile(r"\b(?:environb?|getenv|process\.env|ENV|ENVIRON|Deno\.env|Bun\.env)\b|\bprocess\s*\[")
JQ_ENV = re.compile(r"(?<![.\w$])env\b|\$ENV\b")
PS_VALUE_FLAGS = {"-o", "-O", "-p", "-U", "-u", "-g", "-G", "-t", "-M", "-N"}
ENV_ASSIGN = re.compile(
    r"\b(?:os\.)?environ\s*\[\s*(['\"])\w+\1\s*\]\s*=(?!=)"
    r"|\bprocess\.env(?:\.\w+|\[\s*(['\"])\w+\2\s*\])\s*=(?!=)"
    r"|\bENV\[\s*(['\"])\w+\3\s*\]\s*=(?!=)"
)
ENV_LIST_ACTIONS = {"variable", "export", "arrayvar"}
HISTFILE_REF = re.compile(r"\$(?:HISTFILE\b|\{HISTFILE[^}]*\})")
STRING_LITERAL = re.compile(r"(['\"])((?:\\.|(?!\1).)*?)\1")
GIT_SAFE_CONFIG = ("color.", "user.", "advice.", "log.", "format.", "column.", "status.", "grep.", "i18n.", "init.defaultbranch")
NAME_SAFE = {
    "ls", "stat", "file", "du", "wc", "basename", "dirname", "echo", "printf", "test", "[", "realpath", "readlink",
    "shasum", "md5", "md5sum", "sha1sum", "sha256sum",
}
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
    if not ctx.hands_on and verb != "deleting" and is_secret(str(path)):
        return (
            f"Tripwire: changing secret files is blocked: {path}. "
            "Keys live in the system keychain. Never create .env or secret files."
        )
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
        if not ctx.hands_on:
            problem = locks.path_problem(rel, verb, job.name, MAIN)
            if problem:
                return problem
        if ctx.owner == job or (ctx.owner is None and verb in ("writing", "writing_truncate")):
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
        "Notes may go in plans/, research/, reviews/, memory/ or harness-map/."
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
    lexer = shlex.shlex(text.replace("`", " ; ").replace("\n", "\n ; "), posix=True, punctuation_chars=True)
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


def git_paths_for(sub, rest, cwd=None):
    if sub == "checkout" and "--" not in rest:
        ops = operands(rest, ("-b", "-B", "--orphan", "--conflict"))
        if not ops:
            return []
        if cwd is not None and not is_commit(ops[0], cwd):
            return ops
        return ops[1:]
    return operands(rest, ("-s", "--source", "-b", "-B"))


def git(args, cwd):
    try:
        return subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, timeout=5)
    except (OSError, subprocess.SubprocessError):
        return None


def protected_hits(names):
    return [n for n in names if any(n == p or n.startswith(p + "/") for p in PROTECTED)]


def files_problem(names, what, ctx=None):
    hits = protected_hits(names)
    if hits:
        return f"Tripwire: {what} would change {hits[0]}. Tripwires and hook settings are changed by a human only."
    if ctx is not None and not ctx.hands_on:
        job = job_root(ctx.cwd)
        if job is not None:
            for name in names:
                problem = locks.path_problem(name, "writing", job.name, MAIN)
                if problem:
                    return problem
    return None


def same_commit(a, b, cwd):
    left, right = git(["rev-parse", "--verify", "--quiet", a + "^{commit}"], cwd), git(["rev-parse", "--verify", "--quiet", b], cwd)
    return left is not None and right is not None and left.returncode == 0 and left.stdout == right.stdout


def tree_problem(rev, sub, ctx):
    if same_commit(rev, "HEAD", ctx.cwd):
        return None
    head = git(["rev-parse", "HEAD"], MAIN)
    diff = None
    if head is not None and head.returncode == 0:
        diff = git(["diff", "--quiet", rev, head.stdout.strip(), "--", *PROTECTED], ctx.cwd)
    if diff is None:
        return f"Tripwire: can't check what git {sub} {rev} would change. Ask a human."
    if diff.returncode == 1:
        return (
            f"Tripwire: {rev} has different tripwires from the main copy, so git {sub} would change them. "
            "Merge main first, or ask a human."
        )
    if not ctx.hands_on:
        job = job_root(ctx.cwd)
        if job is not None:
            changed = git(["diff", "--name-only", rev, "HEAD"], ctx.cwd)
            if changed is None or changed.returncode != 0:
                return f"Tripwire: can't check what git {sub} {rev} would change. Ask a human."
            for rel in changed.stdout.splitlines():
                problem = locks.path_problem(rel, "writing", job.name, MAIN)
                if problem:
                    return problem
    return None


def is_commit(rev, cwd):
    found = git(["rev-parse", "--verify", "--quiet", rev + "^{commit}"], cwd)
    return found is not None and found.returncode == 0


def target_revs(sub, rest, ctx):
    revs = []
    for i, arg in enumerate(rest):
        if arg in ("-s", "--source", "--onto") and i + 1 < len(rest):
            revs.append(rest[i + 1])
        elif arg.startswith(("--source=", "--onto=")):
            revs.append(arg.split("=", 1)[1])
    before = rest[:rest.index("--")] if "--" in rest else rest
    value_flags = ("-b", "-B", "-c", "-C", "--orphan", "-m", "-X", "-s", "--source", "--onto", "--strategy", "-F", "--file", "--conflict")
    for arg in operands(before, value_flags):
        arg = "@{-1}" if arg == "-" else arg
        if is_commit(arg, ctx.cwd):
            revs.append(arg)
    if sub in ("merge", "rebase") and not revs and "--root" not in rest:
        revs.append("@{upstream}")
    return revs


def changed_by_commits(revs, ctx):
    names = []
    for rev in revs:
        shown = git(["log" if ".." in rev else "show", "--format=", "--name-only", rev], ctx.cwd)
        if shown is None or shown.returncode:
            return None
        names += shown.stdout.splitlines()
    return names


def check_git_in_job(sub, rest, ctx):
    if any(a in ("--continue", "--abort", "--quit", "--skip") for a in rest):
        return None
    if sub in ("add", "commit", "push", "fetch", "mv", "rm", "clean", "worktree", "format-patch"):
        return None
    if sub == "tag" and not any(a in ("-d", "--delete", "-f", "--force") for a in rest):
        return None
    if sub in ("branch", "tag"):
        return f"Tripwire: deleting, renaming or forcing a {sub} changes what every copy shares. Ask a human."
    if sub == "config":
        return "Tripwire: git settings are shared by every copy. Changing them needs a human."
    if sub == "stash":
        action = rest[0] if rest else "push"
        if action in ("push", "save") or action.startswith("-"):
            return None
        if action in ("pop", "apply"):
            ref = (operands(rest[1:]) or ["stash@{0}"])[0]
            shown = git(["stash", "show", "--name-only", "--include-untracked", ref], ctx.cwd)
            if shown is None or shown.returncode:
                return "Tripwire: can't check what this stash changes. Ask a human."
            return files_problem(shown.stdout.splitlines(), f"git stash {action}", ctx)
        return "Tripwire: the stash is shared by every copy. Dropping or clearing it needs a human."
    if sub == "apply":
        patches = operands(rest)
        if not patches:
            return "Tripwire: can't see which files a patch from stdin changes. Save it to a file first."
        options = [a for a in rest if a.startswith(("-p", "--directory"))]
        stat = git(["apply", "--numstat", *options, *patches], ctx.cwd)
        if stat is None or stat.returncode:
            return "Tripwire: can't read this patch to check it."
        return files_problem([line.split("\t")[-1] for line in stat.stdout.splitlines()], "git apply", ctx)
    if sub in ("cherry-pick", "revert"):
        names = changed_by_commits(operands(rest, ("-m", "--mainline", "-X", "--strategy-option")), ctx)
        if names is None:
            return f"Tripwire: can't check what git {sub} would change. Ask a human."
        return files_problem(names, f"git {sub}", ctx)
    if sub in ("merge", "rebase", "reset", "switch", "checkout", "restore", "read-tree"):
        return first_problem(tree_problem(rev, sub, ctx) for rev in target_revs(sub, rest, ctx))
    if sub == "pull":
        return "Tripwire: git pull can bring in anything. Use git fetch, then git merge, so each part is checked."
    return f"Tripwire: git {sub} isn't on the list of git commands a job copy may run. Ask a human."


PUSH_VALUE_FLAGS = ("-o", "--push-option", "--repo", "--receive-pack", "--exec")


def push_forces_or_deletes(rest):
    for arg in rest:
        if arg == "--":
            return False
        if arg.startswith(("--force", "--mirror", "--delete", "--prune")):
            return True
        if arg.startswith("-") and not arg.startswith("--") and {"f", "d"} & set(arg[1:]):
            return True
    return False


def check_git(args, ctx):
    cwd = ctx.cwd
    i = 0
    while i < len(args) and args[i].startswith("-"):
        arg = args[i]
        if arg.startswith(("--git-dir", "--work-tree")) and not ctx.hands_on:
            return "Tripwire: git with --git-dir or --work-tree can reach another copy. Stop and ask a human."
        if arg.startswith(("--config-env", "--exec-path=")) and not ctx.hands_on:
            return "Tripwire: this git option can run other programs. Stop and ask a human."
        if arg == "-C" and i + 1 < len(args):
            cwd = resolve(args[i + 1], cwd)
            i += 2
        elif arg == "-c" and i + 1 < len(args):
            if not ctx.hands_on and not args[i + 1].lower().startswith(GIT_SAFE_CONFIG):
                return f"Tripwire: git -c {args[i + 1].split('=')[0]} can run other programs. Stop and ask a human."
            i += 2
        elif arg == "--namespace":
            i += 2
        else:
            i += 1
    ctx = replace(ctx, cwd=cwd)
    sub = args[i] if i < len(args) else ""
    rest = args[i + 1:]
    if sub == "push" and not ctx.hands_on:
        refspecs = operands(rest, PUSH_VALUE_FLAGS)[1:]
        if push_forces_or_deletes(rest) or any(r.startswith(("+", ":")) for r in refspecs):
            return "Tripwire: force pushes and remote deletes need a human."
        if any(r.split(":")[-1].removeprefix("refs/heads/") in ("main", "master") for r in refspecs):
            return "Tripwire: pushing to main needs a human."
    if sub == "clean":
        return check_change(cwd, "deleting", ctx)
    if sub == "worktree" and rest[:1] in (["remove"], ["move"]):
        targets = operands(rest[1:])
        return changes(targets[:1], "deleting", ctx) or changes(targets[1:], "writing", ctx)
    if sub == "worktree" and rest[:1] == ["add"]:
        problem = changes(operands(rest[1:], ("-b", "-B", "--reason"))[:1], "writing", ctx)
        if problem:
            return problem
    if sub in GIT_PATH_WRITERS and cwd is not None:
        problem = changes(git_paths_for(sub, rest, cwd), "writing", ctx)
        if problem:
            return problem
    if ctx.hands_on or git_reads_only(sub, rest):
        return None
    if cwd is None:
        return "Tripwire: can't tell which copy this git command runs in. Use a plain folder path."
    if in_main_copy(cwd):
        return (
            f"Tripwire: git {sub} changes the main copy. "
            "Do it in your job copy (.reins/jobs/<job>), or stop and ask a human."
        )
    if job_root(cwd) is None:
        return None
    return check_git_in_job(sub, rest, ctx)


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


def check_code(code, ctx, inline=True):
    literals = [m.group(2) for m in STRING_LITERAL.finditer(code)]
    if inline:
        secret = next((s for s in literals if s and reads_secret(s, ctx.cwd, samples=False)), None)
        if secret:
            return read_blocked(secret)
    if inline and not ctx.hands_on and "REINS_HANDS_ON" in code:
        return "Tripwire: REINS_HANDS_ON can only be set by a human."
    if inline and not ctx.hands_on and ENV_DUMP.search(ENV_ASSIGN.sub("", code)):
        return "Tripwire: printing environment settings can expose secrets."
    if ctx.hands_on or not WRITE_CODE.search(code):
        return None
    if ctx.cwd is None or in_main_copy(ctx.cwd):
        return (
            "Tripwire: code that changes files can't run on the main copy. "
            "Run it inside your job copy, or write notes with a plain file write."
        )
    if REACHES_OUT.search(code):
        return "Tripwire: code that builds paths from your home folder or settings can't be checked. Write the paths out in full."
    home = Path.home()
    for literal in literals:
        if (
            not literal
            or literal in ("r", "w", "a", "rb", "wb", "ab", "r+", "w+", "a+", "utf-8", "utf8")
            or any(c in literal for c in "$`\n")
            or literal.startswith(("http://", "https://", "-"))
        ):
            continue
        if literal.startswith(("/", "~")) or literal == ".." or "../" in literal or "/" in literal or "." in literal:
            path = resolve(literal, ctx.cwd)
            if path is not None and (inside(path, MAIN) or inside(path, home)):
                problem = check_change(path, "writing", ctx)
                if problem:
                    return problem
    return None


def script_problem(token, kind, ctx):
    path = resolve(token, ctx.cwd)
    if path is None:
        return "Tripwire: can't tell which script this runs. Write the full path out, with no variables."
    if job_root(path) is not None:
        return None
    if in_main_copy(path) and path.relative_to(MAIN).parts[0] not in NOTES:
        return None
    try:
        with open(path, "rb") as handle:
            data = handle.read(1_000_000)
    except OSError:
        return f"Tripwire: can't read {token} to check it. Write the script in one step and run it in the next."
    if b"\0" in data[:4096]:
        return None
    text = data.decode("utf-8", "replace")
    first = text.split("\n", 1)[0]
    if kind is None:
        if first.startswith("#!") and not any(s in first for s in ("sh", "bash", "zsh")):
            kind = "code"
        else:
            kind = "shell"
    if kind == "shell":
        return check_shell(text, replace(ctx, depth=ctx.depth + 1))
    return check_code(text, ctx, inline=False)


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


def find_may_hit_secrets(rest):
    names = [rest[i + 1] for i, a in enumerate(rest[:-1]) if a in ("-name", "-iname")]
    if not names or any(a in ("-o", "-or", "!", "-not", "-path", "-ipath", "-regex") for a in rest):
        return True
    return any(fnmatch.fnmatch(sample.lower(), n.lower()) for n in names for sample in SECRET_SAMPLES)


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
                problem = changes(roots, "writing", ctx)
                if problem:
                    return problem
            if program not in NAME_SAFE and find_may_hit_secrets(rest):
                return "Tripwire: find -exec can read secret files. Pick files with -name '*.ext', or use rg or git grep."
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


def in_place_files(rest):
    files, skip, has_code = [], False, False
    for arg in rest:
        if skip:
            skip = False
        elif arg.startswith("-") and arg != "-":
            if arg in ("-e", "-E") or re.match(r"^-[a-zA-Z0-9.]*[eE]$", arg):
                skip = has_code = True
        else:
            files.append(arg)
    return files if has_code else files[1:]


def expand(token, variables):
    return re.sub(r"\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?", lambda m: variables.get(m.group(1), m.group(0)), token)


def check_command(name, rest, ctx, stdin):
    if name in WRAPPER_VALUE_FLAGS:
        inner = unwrap(name, rest)
        return check_command(os.path.basename(inner[0]), inner[1:], ctx, stdin) if inner else None
    if name in ("sudo", "su", "doas"):
        return "Tripwire: sudo needs a human."
    if name == "printenv":
        return "Tripwire: printing the environment can show secrets."
    if name == "env":
        if not ctx.hands_on and any(a.startswith("REINS_HANDS_ON=") for a in rest):
            return "Tripwire: REINS_HANDS_ON can only be set by a human."
        left = [a for a in operands(rest, ("-u", "-S", "-P")) if not ASSIGNMENT.match(a)]
        if not left:
            return "Tripwire: printing the environment can show secrets."
        return check_command(os.path.basename(left[0]), left[1:], ctx, stdin)
    if not ctx.hands_on:
        if name in SHELLS or name in INTERPRETERS or re.fullmatch(r"python3(\.\d+)?", name):
            helper_at = next((i for i, a in enumerate(rest) if os.path.basename(a) == "secrets"), None)
            if helper_at is not None:
                problem = check_command("secrets", rest[helper_at + 1:], ctx, stdin)
                if problem:
                    return problem
        if name == "set" and (
            not rest
            or any(
                a == "-p" or (a.startswith("-") and not a.startswith("--") and "p" in a[1:])
                for a in rest
            )
        ):
            return "Tripwire: printing environment settings can expose secrets."
        if name == "compgen" and (
            any(a.startswith("-") and not a.startswith("-A") and ("v" in a[1:] or "e" in a[1:]) for a in rest)
            or any(a == "-A" and rest[i + 1:i + 2] and rest[i + 1] in ENV_LIST_ACTIONS for i, a in enumerate(rest))
            or any(a.startswith("-A") and a[2:] in ENV_LIST_ACTIONS for a in rest)
        ):
            return "Tripwire: printing environment settings can expose secrets."
        if name in ("history", "fc"):
            return "Tripwire: reading shell history is blocked."
        if env_dump_command(name, rest):
            return "Tripwire: printing environment settings can expose secrets."
        if name == "security" and security_reads_keychain(rest):
            return "Tripwire: querying the system keychain directly is blocked."
        if name in ("secret-tool", "op"):
            return "Tripwire: querying the system keychain directly is blocked."
        if name == "secrets":
            opts = rest[:rest.index("--")] if "--" in rest else rest
            kc_args, idx, bad_opts = [], 0, False
            while idx < len(opts):
                arg = opts[idx]
                if arg in ("--name", "--env", "--service"):
                    if idx + 1 >= len(opts):
                        bad_opts = True
                        break
                    idx += 2
                    continue
                if arg == "--keychain":
                    if idx + 1 >= len(opts):
                        bad_opts = True
                        break
                    kc_args.append(opts[idx + 1])
                    idx += 2
                    continue
                if arg.startswith("--keychain="):
                    kc_args.append(arg.split("=", 1)[1])
                idx += 1
            allowed_roots = tuple(Path(os.path.realpath(t)) for t in ("/tmp", "/var/folders"))
            if bad_opts or not kc_args or not all(
                k.strip()
                and k.endswith(".keychain-db")
                and (p := resolve(k, ctx.cwd)) is not None
                and any(inside(p, r) for r in allowed_roots)
                for k in kc_args
            ):
                return "Tripwire: querying real keychain secrets requires a human (REINS_HANDS_ON=1)."
        job = ctx.owner or (job_root(ctx.cwd) if ctx.cwd else None)
        problem = locks.command_problem(name, rest, job.name if job else None, MAIN)
        if problem:
            return problem
    if name in ("source", "."):
        return script_problem(rest[0], "shell", ctx) if rest else None
    if name in SHELLS or name == "eval":
        script = None
        if name == "eval":
            script = " ".join(rest)
        else:
            for i, arg in enumerate(rest[:-1]):
                if arg.startswith("-") and not arg.startswith("--") and "c" in arg:
                    script = rest[i + 1]
                    break
        if script is None and name in SHELLS:
            files = operands(rest, ("-o", "+o", "-O", "+O"))
            if files:
                return script_problem(files[0], "shell", ctx)
            script = "\n".join(stdin) or None
        return check_shell(script, replace(ctx, depth=ctx.depth + 1)) if script else None
    if name in INTERPRETERS or re.fullmatch(r"python3(\.\d+)?", name):
        if name in ("perl", "ruby") and any(re.match(r"^-[lnpas0]*i", a) for a in rest):
            problem = changes(in_place_files(rest), "writing", ctx)
            if problem:
                return problem
        code = code_of(name, rest)
        if code is None:
            if "-m" in rest:
                return None
            files = operands(rest, ("-W", "-X", "-I", "-r", "--require", "-M"))
            if files and files != ["-"]:
                return script_problem(files[0], "code", ctx)
            code = "\n".join(stdin) or None
        return check_code(code, ctx) if code else None
    if name in DELETERS:
        ops = operands(rest)
        if not ctx.hands_on:
            job = ctx.owner or (job_root(ctx.cwd) if ctx.cwd else None)
            if job is not None:
                problem = first_problem(locks.delete_glob_problem(op, job.name, MAIN) for op in ops)
                if problem:
                    return problem
        return changes(ops, "deleting", ctx)
    if name == "find":
        return check_find(rest, ctx)
    if name in SEARCHERS:
        return check_search(name, rest, ctx)
    if name == "xargs":
        inner = operands(rest, ("-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a", "-J", "-R", "-S"))
        program = os.path.basename(inner[0]) if inner else "echo"
        if program in DELETERS | WRITERS | SHELLS | INTERPRETERS | {"sed", "gsed", "git"}:
            return "Tripwire: can't check which files xargs will change. List the files directly."
        if program not in NAME_SAFE:
            return "Tripwire: xargs can read any file it is given, secrets too. Use rg or git grep, or name the files directly."
        return None
    if name == "patch":
        for i, arg in enumerate(rest[:-1]):
            if arg in ("-o", "--output", "-d", "--directory"):
                return changes([rest[i + 1]], "writing", ctx)
        files = operands(rest, ("-i", "--input", "-F", "-r", "-z", "-B", "-D", "-V", "-Y"))
        return changes(files[:1], "writing", ctx) if files else check_change(ctx.cwd, "writing", ctx)
    if name in ("tar", "bsdtar", "gtar", "unzip"):
        return check_archive(name, rest, ctx)
    if name in ("cp", "ln", "install", "rsync", "ditto"):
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


def assign(text, variables, ctx):
    key, value = text.split("=", 1)
    if key == "REINS_HANDS_ON" and not ctx.hands_on:
        return "Tripwire: REINS_HANDS_ON can only be set by a human."
    if reads_secret(value, ctx.cwd, samples=False):
        return read_blocked(value)
    variables[key] = value
    return None


def env_dump_command(name, rest):
    if name in ("awk", "gawk", "mawk", "nawk"):
        return any("ENVIRON" in a for a in rest)
    if name in ("jq", "gojq"):
        return any(JQ_ENV.search(a) for a in rest)
    if name == "launchctl":
        return rest[:1] in (["getenv"], ["export"])
    if name == "ps":
        skip = False
        for arg in rest:
            if skip:
                skip = False
            elif arg in PS_VALUE_FLAGS:
                skip = True
            elif arg.startswith("-"):
                if "E" in arg[1:]:
                    return True
            elif arg.isalpha() and "e" in arg:
                return True
    return False


KEYCHAIN_READERS = (
    "find-generic-password", "find-internet-password", "find-certificate", "find-identity",
    "dump-keychain", "export",
)


def security_reads_keychain(args):
    for i, arg in enumerate(args):
        if arg == "--":
            sub = args[i + 1] if i + 1 < len(args) else ""
            break
        if not arg.startswith("-") or arg == "-":
            sub = arg
            break
        if "i" in arg[1:] or "p" in arg[1:]:
            return True
    else:
        return False
    return bool(sub) and any(full.startswith(sub) or sub.startswith(full) for full in KEYCHAIN_READERS)


def check_shell(command, ctx):
    if ctx.depth > 3:
        return "Tripwire: this command nests too deep to check. Write it more simply."
    ctx = replace(ctx)
    stack, variables = [], {}
    try:
        text, bodies = split_heredocs(command)
        parsed = list(segments(text))
    except ValueError:
        return "Tripwire: can't read this command (unclosed quotes). Write it more simply."
    for segment in parsed:
        segment = [expand(token, variables) for token in segment]
        if not ctx.hands_on and (
            any(HISTFILE_REF.search(tok) for tok in segment) or any(HISTFILE_REF.search(b) for b in bodies)
        ):
            return "Tripwire: reading shell history is blocked."
        args, writes, reads, stdin = split_redirects(segment, bodies)
        problem = first_problem(
            check_change(resolve(w, ctx.cwd), "writing_truncate", ctx)
            or check_change(resolve(w, ctx.cwd), "writing", ctx)
            for w in writes
        )
        if problem:
            return problem
        while args and ASSIGNMENT.match(args[0]):
            problem = assign(args.pop(0), variables, ctx)
            if problem:
                return problem
        if not args:
            continue
        name, rest = os.path.basename(args[0]), args[1:]
        if name in ("command", "builtin"):
            inner = rest[1:] if rest[:1] == ["-p"] else rest
            if inner and inner[0] in ("export", "declare", "local", "readonly", "typeset"):
                name, rest = inner[0], inner[1:]
        if name in ("export", "declare", "local", "readonly", "typeset"):
            if not ctx.hands_on and (
                not any(not a.startswith(("-", "+")) for a in rest)
                or any(a.startswith("-") and not a.startswith("--") and ("p" in a[1:] or "m" in a[1:]) for a in rest)
            ):
                return "Tripwire: printing environment settings can expose secrets."
            if not ctx.hands_on and any(a == "REINS_HANDS_ON" or a.startswith("REINS_HANDS_ON=") for a in rest):
                return "Tripwire: REINS_HANDS_ON can only be set by a human."
            problem = first_problem(assign(a, variables, ctx) for a in rest if ASSIGNMENT.match(a))
            if problem:
                return problem
            continue
        if "/" in args[0] and name not in WRAPPER_VALUE_FLAGS:
            problem = script_problem(args[0], None, ctx)
            if problem:
                return problem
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
