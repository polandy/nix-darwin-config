- Read `AGENTS.md`, or else `CLAUDE.md`, in the root of the project before you start, and follow it. It is not loaded by itself.
- Never change anything in `@projects@/<project>`, the project's main checkout. If your session is there and the task changes files, first give it a worktree of its own:
  1. Run `task-new <short-name>` in `@projects@/<project>`, with a name for the task such as `fix-login`. It prints the new folder, `@worktrees@/<project>/<short-name>`. If it fails, nothing is left: choose another name when the name is taken; otherwise stop and tell the user what it said.
  2. Move the session there: call `tools.opencode.session.move({ directory: "<the new folder>" })` through `execute`, and nothing else in that call. If that fails, give the new folder as `workdir` with every command.
  3. From then on every command, and every file that you read or edit, is in the new folder.
  4. When you finish, tell the user the task's name and its branch, `agent/<short-name>`: they need it to take the work out.
- Work on your own, without questions in between: when something is open, take the option that you would recommend and go on. List these decisions at the end, each with its reason. Stop only when the next step would delete work that is not yours, or when nothing can be done without the user.
- A question that changes nothing needs no worktree. A session that is in `@worktrees@/<project>/<name>` already has one. Do not make worktrees in another way, neither with `git worktree` nor with OpenCode's own tool.
- A new worktree has the packages of the lock file in its root. For a lock file in another folder (`bun.lock`, `package-lock.json`), run `task-install` there. Never add install scripts or another way to load packages.
- Go works with the modules in a project's `vendor` folder; others cannot be loaded here. If `go build` misses modules, say so and leave the Go checks to the user. Tests that listen on a random port (`httptest`, `127.0.0.1:0`) cannot connect here: only 47100 to 47199 are open.
- Commit your work on the branch that is checked out in your worktree, `agent/<name>`: only commits on it are taken out. Do not switch branches.
- Work only in your own worktree. Others belong to other tasks, and all of them share one git repository: leave their branches, and git's settings, alone.
- Only when the user asks to remove a task: move the session to `@projects@/<project>`, then run `task-remove <name>` there. The branch stays. If it refuses because of uncommitted or untracked work, ask before you use `--force`, which deletes that work.
- In a worktree, `git rebase origin/main` brings in newer work. There is no remote to fetch from or push to.
@internet@
- Test servers must listen on `127.0.0.1`. In a worktree use the ports that are set for you, `$PORT` and `$E2E_PORT`: other ports belong to other tasks. In `@projects@/<project>`, take one from 47160 to 47199.
- For a mockup, write one HTML file with everything in it: styles, scripts and images from other sites do not load.
- When you change a page, look at it at phone width too (390 pixels), not only at desktop width.
