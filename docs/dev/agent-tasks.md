# A worktree, a branch and ports per task

How several tasks of one project run side by side in the [OpenCode server](agent-opencode.md) of the agent account. Use: [ammi.md](../user/ammi.md#tasks-in-parallel).

```
~/tasks/workspace/s/<project>      main checkout, branch agent/<project>; refs/remotes/origin/main = the commit of the last new or refresh
~/tasks/workspace/wt/<slug>        one task, branch agent/<slug>, from origin/main
~/tasks/workspace/wt/.env-<slug>   its ports
```

**Worktree.** OpenCode makes it (`POST /api/worktree`, the app's "New worktree") and picks the slug, such as `kind-panda`. `worktree.directory` in the server's config puts it beside `s`, so inside what the sandbox may write. One folder serves all projects, so a slug is unique across them. It then runs the project's start command as `bash -lc`; when that fails, it removes the worktree again and the app shows the command's last words.

**`task-start`** is that command, on the server's `PATH`:

1. `agent/<slug>` from `origin/main`, whatever the main checkout has. An existing branch is never reused: it refuses.
2. Ports: under a lock (`wt/.lock`) it reads all `wt/.env-*`, drops those whose worktree is gone, and takes the first free ten of four from 47120. None free: it refuses.
3. With a bun lock file: `bun install --frozen-lockfile --ignore-scripts` through the proxy.

On any failure it removes its branch and its file; OpenCode does not.

**Ports** of slot n (0 to 3), all from 47120 + 10n:

| Variable | Port |
|----------|------|
| `E2E_PORT` | +0 |
| `E2E_FEED_PORT` | +1 |
| `E2E_OIDC_PORT` | +2 |
| `E2E_CHRISTMAS_PORT` | +3 |
| `PORT` | +4 |

The plugin `task-env.js`, in the server's config directory, puts them into the environment of every shell command, by the folder of the command, else of the session. Everything that runs in a session waits for the plugins; a bare `POST /api/shell` right after the worktree was made does not, and gets no ports. It takes only `<NAME>PORT=<number>` from the file, because the agent can write it.

**`origin/main`** is only a ref: the clone has no remote. `agent-run new` and `refresh` set it. `refresh` merges into `agent/<project>` as before and touches no other branch and no worktree; it sets the ref last, so when the merge fails nothing has changed. A running task takes the newer main with `git rebase origin/main`.

**`agent-run result workspace/<project> <slug> <file>`** bundles `agent/<slug>` since the commit of the last `new` or `refresh`, which is read from `ro`, not from the ref that the agent could move.

**Removing** a worktree, in the app or through `DELETE /api/worktree`, frees its slot and keeps its branch. Uncommitted or untracked files need `force`; the app asks.

**Not separated**: worktrees of a project share `.git`, and all sessions share the sandbox. One task can damage another. It opens nothing outside.

**Tests**: `tests/task.sh` (`task-start` and the plugin), `tests/run.sh` (`origin/main`, `refresh` beside open tasks, `result` with a slug), `tests/opencode.sh` (the real server in macOS' sandbox and login shell; CI only).
