// Gives every shell command in a task's worktree the ports that task-start wrote to <worktrees>/<project>/.env-<slug>.
import { readFile } from "node:fs/promises"
import path from "node:path"

export default {
  id: "task-env",
  async setup(ctx) {
    const worktrees = "@worktrees@"
    await ctx.shell.hook("create.before", async (event) => {
      const here = ctx.location.directory
      for (const directory of [path.resolve(here, event.cwd), here]) {
        const [project, slug = ""] = path.relative(worktrees, directory).split(path.sep)
        if (![project, slug].every((name) => /^[a-z0-9-]+$/.test(name))) continue
        const lines = await readFile(path.join(worktrees, project, `.env-${slug}`), "utf8").catch(() => "")
        for (const [, name, port] of lines.matchAll(/^([A-Z0-9_]*PORT)=(\d+)$/gm)) event.env[name] = port
        return
      }
    })
  },
}
