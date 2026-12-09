---
name: pins
description: Pins outside skills and MCP servers to the exact version a human checked, and refuses a run when one changed. Use when adding a skill from outside, adding an MCP server, or when run-job says a pin failed.
---

# Pins

Outside code runs only as a human checked it.

## What gets pinned

- **Outside skills**: a skill whose `SKILL.md` frontmatter has `source:`. The whole folder is hashed.
- **MCP servers**: every server in `.mcp.json`. Its command, arguments and environment values are hashed (a value like `NODE_OPTIONS=--require x.js` changes what runs; only the hash is stored), and so is its full `tools/list` answer (names, descriptions, inputs).
- `npx`, `uvx`, `bunx` and `pnpx` servers need an exact version: `package@1.2.3`.
- Only local (stdio) servers can be pinned for now.

## Run

    .agents/skills/pins/pins check            # pins match the files
    .agents/skills/pins/pins check --tools    # and each server still lists the same tools
    .agents/skills/pins/pins add <name> --checked-by <who>
    .agents/skills/pins/pins mcp-config       # pinned servers, for claude --mcp-config

## Rules

- Adding a pin is a new add-on: it needs a human's yes. Write who checked it in `--checked-by`.
- `add` and `check --tools` start the server once on this Mac to read its tools. Only do it for a server a human has looked at.
- `run-job` runs `check --tools` before every build and gives the Builder only pinned servers.
- The Builder can't write `pins.lock` or `.mcp.json`.
- A pin can't see a server that changes what a tool does while its description stays the same, or one that was poisoned before it was first pinned.
