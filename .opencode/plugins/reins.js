import { spawnSync } from "node:child_process"
import path from "node:path"

const FAILED = "Tripwire: the safety check itself failed. Stop and tell a human."

export const ReinsTripwires = async ({ directory, worktree }) => ({
  "tool.execute.before": async (input, output) => {
    const script = path.join(worktree || directory, "tripwires/connectors/opencode.py")
    const result = spawnSync("python3", [script], {
      input: JSON.stringify({ tool: input.tool, args: output.args, directory }),
      encoding: "utf8",
    })
    let verdict
    try {
      verdict = JSON.parse(result.stdout)
    } catch {
      verdict = { deny: FAILED }
    }
    if (verdict.deny) throw new Error(verdict.deny)
  },
})
