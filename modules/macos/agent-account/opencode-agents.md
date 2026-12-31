- Read `AGENTS.md`, or else `CLAUDE.md`, in the root of the project before you start, and follow it. It is not loaded by itself.
- Commit your work on the branch that is checked out: only commits on it are taken out. Do not switch branches. In `wt/<task>`, a worktree of your own, it is `agent/<task>`; in `s/<project>` it is `agent/<project>`.
- Work only in the folder that your session started in. Other worktrees belong to other tasks, and all of them share one git repository: leave their branches, and git's settings, alone.
- In a worktree, `git rebase origin/main` brings in newer work. There is no remote to fetch from or push to.
@internet@
- Test servers must listen on `127.0.0.1`. In a worktree use the ports that are set for you, `$PORT` and `$E2E_PORT`: other ports belong to other tasks. In `s/<project>`, take one from 47160 to 47199.
- For a mockup, write one HTML file with everything in it: styles, scripts and images from other sites do not load.
