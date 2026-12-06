import { spawnSync } from "node:child_process"
import path from "node:path"

const FAILED = "Tripwire: the safety check itself failed. Stop and tell a human."
const EDIT_TOOLS = new Set(["write", "edit", "patch"])

export const ReinsTripwires = async ({ directory, worktree }) => {
  const pendingCalls = new Map()
  const connectorPath = (relPath) => {
    const shared = spawnSync("git", ["-C", worktree || directory, "rev-parse", "--path-format=absolute", "--git-common-dir"], { encoding: "utf8" })
    return path.join(path.dirname(shared.stdout.trim()), relPath)
  }

  return {
    "tool.execute.before": async (input, output) => {
      if (input.callID) {
        pendingCalls.set(input.callID, { tool: input.tool, args: output.args })
      }
      const script = connectorPath("tripwires/connectors/opencode.py")
      const result = spawnSync("python3", [script, "--tool", "opencode"], {
        input: JSON.stringify({ tool: input.tool, args: output.args, directory }),
        encoding: "utf8",
      })
      let verdict
      try {
        verdict = JSON.parse(result.stdout)
      } catch {
        verdict = { deny: FAILED }
      }
      if (verdict.deny) {
        if (input.callID) pendingCalls.delete(input.callID)
        throw new Error(verdict.deny)
      }
    },
    "tool.execute.after": async (input, output) => {
      const saved = input.callID ? pendingCalls.get(input.callID) : null
      if (input.callID) pendingCalls.delete(input.callID)
      const tool = saved?.tool || input.tool
      const args = output?.args || saved?.args
      if (!EDIT_TOOLS.has(tool) || !args) return
      const script = connectorPath("tripwires/connectors/after_edit.py")
      const result = spawnSync("python3", [script, "--tool", "opencode"], {
        input: JSON.stringify({ tool, args, directory }),
        encoding: "utf8",
      })
      if (result.status !== 0 && result.stderr) {
        console.error(result.stderr.trim())
      }
    },
  }
}
