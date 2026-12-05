# Reins

An AI workshop: any AI tool works here by the same loop. The rulebook is [AGENTS.md](AGENTS.md).

## What to install

On a Mac, with [Homebrew](https://brew.sh):

| What | Why | How |
| --- | --- | --- |
| Git 2.31 or later | job copies, and the tripwires find the main copy through git | comes with the Xcode Command Line Tools |
| Python 3.9 or later | tripwires, checks, skills | `brew install python` |
| Java 25 | runs the TLA+ checker | `brew install openjdk@25` |
| TLA+ checker (`tla2tools.jar`) | the `formal-check` skill | see below |
| gitleaks 8 | the secret scan before any AI review | `brew install gitleaks` |
| Claude Code (`claude`) | builds; reviews when Antigravity isn't there | `curl -fsSL https://claude.ai/install.sh \| bash` |
| Antigravity CLI (`agy`) 1.5 or later | reviews what Claude Code builds | Antigravity's installer; `agy --version` must work |

Perl and `sandbox-exec` come with macOS. The Reviewer and every proof run inside `sandbox-exec`.

With `agy` on the path, Antigravity reviews. Without it, a fresh read-only `claude` chat does.

Java 25 is keg-only, so it doesn't replace any other Java on the Mac. Reins finds it at `/opt/homebrew/opt/openjdk@25/bin/java`.

The TLA+ checker goes in `~/.reins/tools/`:

    mkdir -p ~/.reins/tools
    curl -fL -o ~/.reins/tools/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar
    shasum -a 256 ~/.reins/tools/tla2tools.jar

The checksum must match `.agents/skills/formal-check/tla2tools.sha256`. That release is rebuilt from every commit, so a later download can differ. If it does, a human checks the new build, then updates the pin.

`REINS_JAVA` and `REINS_TLA_JAR` point to Java and the checker if they're installed somewhere else.

## Check it works

    checks/run

It prints `all N checks pass`, or one line for each failing check.
