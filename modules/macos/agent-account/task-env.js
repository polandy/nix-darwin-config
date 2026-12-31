// Gives every shell command in a task's worktree the ports that task-start wrote to wt/.env-<slug>.
import { readFile } from "node:fs/promises"
import path from "node:path"

export default {
  id: "task-env",
  async setup(ctx) {
    const wt = path.resolve(process.env.HOME, "../wt")
    await ctx.shell.hook("create.before", async (event) => {
      const here = ctx.location.directory
      for (const directory of [path.resolve(here, event.cwd), here]) {
        const slug = path.relative(wt, directory).split(path.sep)[0]
        if (!/^[a-z0-9-]+$/.test(slug)) continue
        const lines = await readFile(path.join(wt, `.env-${slug}`), "utf8").catch(() => "")
        for (const [, name, port] of lines.matchAll(/^([A-Z0-9_]*PORT)=(\d+)$/gm)) event.env[name] = port
        return
      }
    })
  },
}
