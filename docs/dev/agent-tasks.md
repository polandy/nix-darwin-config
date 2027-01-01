# A worktree, a branch and ports per task

How several tasks of one project run side by side in the [OpenCode server](agent-opencode.md) of the agent account. Use: [ammi.md](../user/ammi.md#tasks-in-parallel).

```
/Users/agent/
  opencode/                          the lasting sandbox of the OpenCode server
    projects/<project>/              main checkout, branch agent/<project>; refs/remotes/origin/main = the commit of the last new or refresh
      .git/opencode-worktrees        link to the folder below
    worktrees/<project>/<task>/      one task, branch agent/<task>, from origin/main
    worktrees/<project>/.env-<task>  its ports
    opencode-home/                   HOME of the server
    base-commits/                    read-only for the sandbox: <project>.commit, and <project>.<task>.taken = what the last result took out
    tmp/
  experiments/<name>/                a single task of its own, a sandbox each
    code/ home/ results/ base-commits/ tmp/ vibe-home/
```

The names are in `folders` in `default.nix`, once; the sandbox profile, the probes, the scripts, the plugin, OpenCode's config and the agent's rules get them from there. The server's sandbox has no folder for Vibe, so its probes leave out the three that guard Vibe's config; `agent-run vibe` refuses a project.

There are two ways to a worktree. Both end in `task-start`, so branch, ports and the limit are the same.

**`task-new <name>`**, by the agent. The native app has no worktrees: its sessions start in the main checkout. The rules (`opencode-agents.md`) tell the agent to begin a task that changes files with this command, there. It makes `worktrees/<project>/<name>`, runs `task-start` in it and prints the folder and the branch. A name that has a worktree or a branch `agent/<name>` is refused, and so is any folder but a project's main checkout. When `task-start` fails or the command is stopped, it removes the worktree, branch and file again. OpenCode kills a stopped command after 3 seconds; should that cut the removal short, `task-remove --force <name>` removes the rest.

Then the agent moves its session to the folder with OpenCode's own tool `opencode.session.move`: it needs no plugin and no password, takes effect at the next step, and later commands and relative paths start there. Nothing forces an agent to follow these rules; one that does not works in the main checkout.

**The web app.** OpenCode makes the worktree (`POST /api/worktree`, the app's "New worktree") and picks the slug, such as `kind-panda`. A name is unique per project only. OpenCode has one `worktree.directory` for all projects, relative to the main checkout, and plugins cannot change it; it is `.git/opencode-worktrees`, a link that `agent-run new` makes and `refresh` repairs. Tried with 2.5.1: OpenCode resolves the link before it stores, lists or deletes a worktree, so everything after that knows only the real folder. It then runs the project's start command as `bash -lc`; when that fails, it removes the worktree again and the app shows the command's last words.

**`task-start`** is that command, on the server's `PATH` like `task-new` and `task-remove`:

1. The worktree must be in its project's own folder. When the agent has removed the link, it is not: refused, with the way out, `agent-run refresh` or a session in the main checkout.
2. `agent/<slug>` from `origin/main`, whatever the main checkout has. An existing branch is never reused: it refuses.
3. Ports: under a lock (`worktrees/.lock`) it reads the `.env-*` of all projects, drops those whose worktree is gone, and takes the first free ten of four from 47120. None free: it refuses.
4. With a lock file of bun or npm in the root: `task-install`, which `agent-run install` runs too and the agent in other folders. `bun install --frozen-lockfile --ignore-scripts`, or `npm ci --ignore-scripts`, through the proxy.

On any failure, or when it is stopped, it removes its branch and its file; OpenCode does not.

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

**`agent-run result opencode/<project> <slug> <file>`** bundles `agent/<slug>` since the commit of the last `new` or `refresh`, which is read from `base-commits`, not from the ref that the agent could move. It then notes the commit that the bundle holds in `<project>.<slug>.taken`.

**Removing** a worktree, with `task-remove [--force] <name>` in the main checkout, in the web app or through `DELETE /api/worktree`, frees its slot and keeps its branch. Uncommitted or untracked files need `force`; the web app asks. `task-remove` takes every worktree of the project; OpenCode only those it knows, and it learns of one that `task-new` made when an app refreshes its list.

**`agent-run close opencode/<project> <task>`** ends a task that is merged or given up: worktree, branch, ports and note. `open-tasks.sh` does it inside the sandbox. It refuses, and has removed nothing, when `git status` shows anything (untracked files too, ignored ones not), or when the branch, or where the worktree stands, has commits that neither the base commit nor the noted one contains. `--discard` skips only these two. It refuses as well when the clone or the task's folder is a link or behind one. Directly before the removal it looks at the worktree's `HEAD` again; not closed is the moment of the removal itself: a commit made then on a detached `HEAD` is lost, one on the branch stays. When the server runs and knows the project, it asks `POST /api/worktree/refresh`, so that the server knows worktrees of `task-new` too, then `DELETE /api/worktree`; a server that answers in any other way stops it. Else git removes the worktree. The branch goes only if it still is at the commit that was looked at. `agent-run tasks` lists by the same two questions. Nothing is removed by age.

**Not separated**: worktrees of a project share `.git`, and all sessions share the sandbox. One task can damage another. It opens nothing outside.

## Go modules

Only what is in `vendor` works; `GOPROXY=off` makes everything else fail at once. `go mod download` was measured with a proxy that logs each host: with a complete `go.sum` it asks only `proxy.golang.org`, but that redirects larger modules (`modernc.org/sqlite`, `modernc.org/libc`) to `storage.googleapis.com`, a host on which anyone can have a bucket: a way out for data. The proxy passes TLS through, so it can limit neither path nor method. Without that host a project with SQLite does not build, so none of the Go hosts is open. `proxy.golang.org` alone would also open something: it asks the server of any module path that it is given, and its front end serves other Google services for another `Host` header.

JIT-Pack is such a project: its Go checks cannot run here. Its npm lock file is in `client/`, so neither `install` nor a new worktree loads those packages; the agent runs `task-install` there.

A way that would work, not built: a forward like the model's, for `GOPROXY=http://127.0.0.1:<port>`, `GET` only, only modules in the `go.sum` of the base commit, which follows the redirect itself, outside of the sandbox.

## The door's checks

**Not switched on**: no job, no account and no key, and nothing calls it; CI only builds `modules/macos/agent-account/door/` (`my.agentAccount.doorPackage`) and runs its tests.

The door is to be the only way from a finished task to GitHub. It believes nobody: `agent-door check` takes one request file and prints `refused: <rule>: <reason>`, or `passes` and its result. A reason names a commit or a path at most, the path in escaped ASCII, and repeats no other text of the request; for a private word it says where, not which. An error of git, a list that cannot be read or a request that takes too long is a refusal as well.

| Command | Gets | Does |
|---------|------|------|
| `setup` | The state folder | Makes the state, once; refuses when the folder exists |
| `fetch <project>` | The list of projects, the clones, the off file, GitHub's address for git | Brings the door's clone to GitHub's main before the checks, and makes a missing clone. No token, so the project must be public. When main cannot be fetched, was rewritten or is too big: `refused: fetch`, and the caller must not go on. One fetch may bring 1 GiB (`-max-bytes`): git has no such option, so the door limits the size of a file for itself and git. What an interrupted fetch left is removed before the next, and a clone with a link in place of a folder is refused; two must not run on one clone at the same time. A lock file that a killed git left in the clone does the same until the clone is deleted; the next `fetch` makes it anew |
| `check <request file>` | The request, the lists, the clones, the off file, a new quarantine repository | The rules below, without network and key |
| `push` | On standard input what `check` printed; the list of projects, the clones, the key and the App's two IDs, the state folder, the off file, GitHub's addresses for API and git, the limits | Pushes the branch, creates or updates the PR, prints `PR <number>` |
| `run` | What the other three get, the command that starts the check in its sandbox (`-child`, one word each time), the folders `-in`, `-out`, `-work` and `-main` | Works through the spool folder once: `fetch`, `check` and `push` for each request, with an answer as a file, then brings main up to date for the judge. Prints nothing, or why the run itself ended early. It also ends early with exit code 0 and at most a log line after a signal, when too little time is left and while the off file is there; a missing folder of `-off` is refused |

Every path must be absolute and every address `https`, without user, query or slash at the end; else nothing runs and the exit code is 2. A refusal has exit code 1. A result that cannot be written to standard output, because it is closed or nobody reads it, gives 1 as well, never 0; a push may have been made then, and can be run again. The time limit (`-timeout`, 2 minutes) covers the whole command (for `run` each request, and the whole run gets five times as much), reading standard input included, and ends git, for `fetch` and `push` together with its helpers; SIGTERM, SIGINT, SIGHUP and SIGQUIT do the same. Whatever still hangs then, such as a file that the check left, the door ends at the latest 10 seconds later (`-grace`) with `refused: time`, and its locks with it. For `fetch` and `push` git runs in a process group of its own, so whoever kills the door with SIGKILL must end git as well. The git of `check` stays in the door's group: kill the group. The check that `run` starts has its own group and outlives a killed runner until its own time limit, which a check that was taken over ignores; its folder `check-*` in the work folder is removed by the next run.

A request is one line of JSON (`project`, `task`, `commit`, `title`, `body`), then a git bundle. In this order:

| Rule | Passes |
|------|--------|
| `off` | The off file does not exist, but its folder does. Looked at before the request, before the token is asked for and directly before the push. `run` has read the first line by then |
| `file` | A regular file, no link, of the expected owner; 5 MB at most, its first line 32 KB with exactly the five fields, each once, in this spelling |
| `project`, `task` | The project is on the door's list; the task is a plain slug |
| `bundle` | Version 2, exactly one ref `refs/judge/<task>` at the commit, exactly one prerequisite, which is a commit of main |
| `pack` | `git index-pack --strict`, which also refuses unusual file modes here, in a new bare repository, with the door's clone of main beside it. Not `git fetch`, which does not check the objects of a bundle |
| `title`, `commits` | 1 to 30 commits in a line from the prerequisite, each with one parent, no extra header, `agent <agent@localhost>` as author and committer, 8 KB at most, and a message of one line like `fix(scope): what it does`; the title too. Neither has `www.`, `GH-` before a digit or a CVE or GHSA number |
| `base` | No protected file of main has changed since the prerequisite, so that a branch never carries old workflows. Else: rebase on main |
| `paths` | **Every** commit against its parent: plain files only, executable only where main has it so; no empty folder; paths of printable ASCII without backslash, colon or backtick, 200 characters at most; no two that differ only in case, main's included; none protected |
| `size` | 60 files, counted after each commit; 2 MB for the list of what one commit changes; 3000 changed lines summed over the commits, 512 KB per file; added lines are UTF-8 without NUL |
| `words` | (A path is compared before any refusal that prints it.) No private word in an added line, a path, a commit message, the task, the title or the text; compared without regard to case, width, accents, the number of spaces, characters that show nothing and, in the PR text, emphasis and quotes |
| `text` | 8 KB; letters, digits and punctuation of any language, spaces and line ends. Nothing that GitHub turns into a link, an image, an emoji, a formula, a mention or HTML (only a commit's hash still becomes a link), no backslash and no HTML entity, all compared after NFKC. Code blocks only between lines of three backticks, each closed, with a common language or none, so that the door's footer is always the last thing in the text and in plain sight. Its title is refused in the text, and so are words that mix Latin (the micro sign aside) with Cyrillic, Greek or Armenian letters |

**Result**: after `passes` one line of JSON with the same five fields, `body` with the door's footer (the counts, and the tests of main that the branch changes), and `quarantine`, the new repository. The push takes all of it from there and **never reads the request file again**, which its owner could have changed since.

**Protected paths.** Built in, for every project, in any folder: names that start with a dot, `CLAUDE*.md`, `AGENTS.md`, `GEMINI.md`, `package.json`, lock files, `composer.*`, `Dockerfile*`, `docker-compose*`, `compose.*`, `*.sh`. Each project adds its own in `.github/agent-protected`, read from the door's clone of main; missing, without a pattern or with a line that is not understood: every request is refused. One pattern per line, `#` starts a comment line, case does not count:

| Line | Protects |
|------|----------|
| `*.config.*` | Without a slash: a file or folder of that name anywhere |
| `scripts/`, `src/ci-*` | With a slash: from the root, and all below. `*` stays within one folder |
| `existing:e2e/` | Only what main has; new files are allowed |
| `!e2e/*.spec.ts` | Opens these files again. The last line that matches counts; nothing opens what is built in |

`**`, `[…]`, `{…}`, a space, a comma, or a comment behind a pattern are refused, because they would not do what they look like.

**Private words**: one or more files, one word per line, `#` starts a comment. An address with a mask counts as the address before the mask. A file that is missing, holds no word or is not plain UTF-8 (a byte order mark counts) refuses every request.

The owner's uid, the lists, the clones, git, the off file and the new repository are arguments. The repository stays for `push`; the caller removes it afterwards. Git runs with an environment made from nothing, without hooks, system or global configuration, and with every protocol off.

**Checks and push stay apart.** The checks get the request, the lists, the clone of main and the off file; their command has no flag for a key and no code path to one or to a connection. The push gets the checks' result, the quarantine repository, the key and the state, never the request file. Its command has no flag for a request or a quarantine: it takes both from the output of a check that passed, anything else is `refused: result`, and so is a quarantine without the commit, unless the clone of main has it. A commit that an earlier check let through stays allowed as long as the quarantine has it, so the caller must use each result once and at once. `push` checks only the form of its standard input and cannot tell who wrote it: **its caller is trusted** to pass on what `check` printed, unchanged, and nobody else may start it.

**One request, all steps** (`door/run.go`). `run` is that caller, for each request in turn. It reads the request's first line for the project, which `fetch` looks up in the list, and then starts `check` as a child: the words of `-child`, the door's own program, the arguments of `check`. Without `-child` nothing runs. `fetch` and `push` stay in the runner.

- The child gets an empty environment, and as arguments only the owner's uid, the time limit, the lists, the clones, git, the off file, a new quarantine and the request file. Nothing tells it of the key, the App or the state; keeping it from reading them is the sandbox's work.
- It has a process group of its own, git included, and the time limit or a signal to the runner ends the whole group. What the check leaves running in this group is ended before the push. A process that left the group (`setsid`) goes on: the sandbox profile must keep it from seeing other processes, and the account's job has to end it. The profile must let the check write only inside its own `check-*` folder, never directly in `-work`.
- Of its output only two things count: one line with a refusal in printable ASCII, its reason 1000 characters at most, or a result with exit code 0 that names the same project, task, commit and title as the runner has read, a text that starts with the same text, and the quarantine that the runner chose. Anything else is `refused: check`, also when the request was changed in between.
- **A check that was taken over** can say `passes` to anything. Then the requested commit goes out with whatever content, messages, title and text it has, against the rules `bundle` and `title` to `text`, with a pack of up to 64 MB, and with other text in place of the door's footer. The check can read the private words and the clones, so it could write them into the PR's text. What still holds, because the push or the runner sees to it: project, task and branch, main as the PR's base, exactly this commit and its history, `git index-pack --strict`, the limits, the lease, and the off file.
- The result is used once and at once. The quarantine is removed after the answer, after a refusal too.

**The spool folder** (`door/spool.go`). One run at a time, by a lock on `run.lock` in the state folder, where the check cannot hold it, provided that its sandbox profile denies opening anything there (reading is enough to lock); a second one logs `busy`, ends with exit code 0 and does nothing. The folders are opened without following a link. `-in` and `-work` must be on one volume, and so must the state folder and `-main`. The state folder has the group of `-main`, though no rights for it: on macOS a file gets the group of the folder in which it was made, and the judge reads the bundle through its group. Only the door may write into `-out` and `-main`; the judge only reads there.

1. What an earlier run left is removed: half answers, quarantines, requests that have their answer. Entries that it had only moved out of the way (`junk-*`) come after the requests, as in step 2.
2. Every `<id>.req` in `-in` (a plain file; the id is a slug of 64 characters at most) is moved into the work folder. Files under a dot name stay for 10 minutes, because they are still being written. Everything else gets another name at once (a folder stays in `-in`, as `.junk-*`), so that a good request can come under the old one, and is removed after the requests, so that it cannot hold them up. A request that takes its place in between is handled like any other; only when it replaced a folder and the run is killed in that moment, or cannot move it on, is it removed after 10 minutes without an answer. An id that is waiting or has its answer is taken: the second request is removed, and only the log says so.
3. In the work folder a request is called `<since>.<tries>.<id>`, and the names are the queue. A try is counted by renaming the file, before it is made, and puts the request behind the others. So in one run a slow one costs the others its own time limit at most. The run starts no request that its time is too short for, and none after one that still hangs when its limit and half of `-grace` are over, because that one may have the locks: the rest waits for the next run.
4. `out/<id>.json` is `{"pr":5}` or `{"refused":"refused: …"}`, mode 640, written under a dot name and renamed. An existing one is never replaced. Before the first try the run makes sure that it can write there. Only the door may delete answers: an id without its answer is free again. It does not do so yet.
5. `fetch`, `github`, `token`, `time` and `off` are tried three times in all, in separate runs, then the refusal is the answer. Every other refusal is final. While the off file is there, requests wait and no try is counted. When the third try was killed, or its answer could not be written (disk full), the answer is `refused: time`. **A refusal does not prove that there is no PR**: a try can make one and lose GitHub's answer or its own, and a later try then ends with any refusal, a final one such as `base` or `limits` too.
6. The log is standard error, one line of JSON for each request, after its answer: time, result (`published`, `refused`, `waits`), rule, project, task, commit, PR number. Project, task and commit are only there once they have passed their check. `stuck` with a count says how many entries could be neither moved nor removed, a quarantine included; removing waits a tenth of `-grace`. A log that is closed or that nobody reads is given up for this run and changes no answer. `busy` is a second run; `main` with a rule and a project says what step 7 could not do, `main` with the rule `skipped` that no time was left for the other projects, or for any.
7. After the requests, and also without one, each project on the list is fetched, as long as there is time for it. `<project>.bundle` in `-main` has only `refs/heads/main`, mode 640, and is replaced as a whole when main has moved. The door makes it in the state folder, under a random name, and git writes it through the open file; what a killed run left there (`main-*.half`) is removed first. Whatever else lies under its name in `-main` is replaced too. When that fails, because of a folder there for example, it is logged and the old one stays. The project whose clone was looked at longest ago comes first. A clone with more than 20 packs (`-packs`) is then repacked. Each project has the time limit of a request; what fails waits for the next run.

**Push** (`door/push.go`, `door/github.go`). In this order, one push at a time (the lock is on the key file); after a refusal it can be run again:

1. Off file, project, task and commit once more, and the state can be read. From the quarantine the push takes only the bytes of its one pack, a regular file of 64 MB at most, and indexes them anew with `git index-pack --strict` in a new repository in the state folder, with the door's own clone beside it. The check wrote everything else there: a configuration could make git start a program, which would get the token; another store or a forged commit graph could send more than the commit. So the commit's hash fixes which commits and files are sent, and later changes to the quarantine count for nothing. It does not fix how they are compressed: a check that was taken over could hide some data there. The pack or the clone of main has the commit. The repository is removed at the end, that of a killed push before the next.
2. The attempt is counted, see the limits. So a task over its number of attempts asks GitHub for nothing.
3. With the App's key, which must belong to the door's own account and be closed to its group and all others, a token for this one repository with exactly `contents: write` and `pull_requests: write` (GitHub adds `metadata: read`). A reply with other rights or another repository is refused. So is every unexpected answer, a redirect included; none is followed.
4. GitHub is asked for every PR of `agent/<task>`. One that is closed or merged is `refused: pr` before anything is pushed, and the task's place is free again unless another PR of it is open; one into another branch than main is refused too. So is an answer with another task's PR, because then the right one could be missing, with a PR that is neither open nor closed, or with 100 PRs, because there could be more on a second page. Then the task takes a place, see the limits.
5. GitHub is asked where `agent/<task>` is. It must be where the door left it, or at the commit that an interrupted push was about to set; not there if the door never pushed it. Else the branch is someone else's, or was deleted: refused. Only one deleted before the door saw its first push confirmed is made again. A push that GitHub carries out only after a later run has begun is refused from then on, too: the owner has to look at it.
6. The commit is written down, the off file looked at again, then `git push --force-with-lease` with the place from step 5 as the lease. If the branch already is at the commit, only the state is brought up to date.
7. The off file is looked at once more, then the PR into main is created, or the open one gets the new title and text. After a crash or a lost answer the next run finds in step 4 what is there: a missing PR is created without a second push, an existing one is updated, never a second one made. The answer must name the PR of this task into main and, for an update, the same number.

`git index-pack` and `git push` read the pack, which the check wrote, in the account that can read the key. So every git of the runner gets a sandbox too, see below.

Git gets the token through its environment, never as an argument, for the one address of GitHub and with only that address's protocol allowed. The errors of git and of the connection are dropped, because they could repeat it. A time limit hit in between is refused as `time`.

**The sandbox** (`door-sandbox/`, `my.agentAccount.doorSandbox`; nothing calls it yet). `door-sandbox check` is to be the runner's `-child`, and a program that calls `door-sandbox git` its `-git`. Both become the program in macOS' sandbox, so its process group, signals and exit code are its own. The folders are fixed: `state`, `work` and `clones` in `/private/var/db/agent-door`.

| | The check (`check.sb`) | The runner's git (`git.sb`) |
|---|---|---|
| Writes | Its own `check-*` folder | Its own repository: one clone, or `state/push` |
| Reads | The clones; its request, the list of projects, one or two files of private words; whether the off file exists | The clones |
| Network | None | None; for fetch and push only port 47201 on loopback, where a proxy for `github.com:443` is to listen |
| Git | The real one, in place of the one behind `-git`: there is no sandbox within a sandbox | |

- Both (`base.sb`): programs only from the Nix store, no system service, no signal to processes outside. They see only a few `sysctl` names, and `process-info*` only within the sandbox: each of these two, left open, would show a process that a check left behind the environment of `git push`, and so git's token.
- Arguments that do not look as the runner makes them end the script with exit code 70, before anything starts.
- Before each git, the script ends every other process of the account but its own ancestors. So nobody may run a door command by hand while the job runs, and the script refuses to do this for anyone but the owner of the state folder.
- Limits for each process: 4 GiB more address space than the script has, 300 seconds of CPU time, no core file.
- `door-sandbox probe check`, `git` and `online` try every wall, first outside of the sandbox, where each access must work, then in it. They need the key, the App's file, the private words and all folders in place, `online` also the proxy.

**Limits** (`door/limits.go`, for the push): 12 attempts per task and 30 in all within 24 hours, and 4 tasks with an open PR. The caller passes the numbers and the time. An attempt is written to disk before it is made, so one that fails counts too. Only one that finds no place is taken back, because nothing was pushed. For the same 10 minutes after all places were found taken, a task without one is refused before GitHub is asked.

A task takes its place once GitHub has given the token and the list of its PRs, so one that fails before that holds none. It keeps the place until a push finds its PR closed or merged. When all places are taken and another task needs one, the door asks GitHub about each task that holds one, with a token for that task's repository, and frees those without an open PR: closed, merged, or never made. A task whose last attempt is less than 10 minutes old (`-settle`; one in the future does not count) keeps its place without asking: GitHub may not show its PR yet. What is freed is saved, even when it is not enough. Without a clear answer (an error, a PR without a state, a project that is no longer on the list) the task keeps its place.

The count and the place of each branch are in `state.json`, in a folder that only the door may use, and is replaced as a whole. A file that is missing, broken, locked by another run or not writable refuses the attempt. Only the setup may create folder and file, once: a door that made them itself would forget its limits.

**Tests**: `tests/door-sandbox.sh` (what `door-sandbox` passes on and refuses, with a fake sandbox), `tests/door-macos.sh` (the probes in the real sandbox, and each wall taken out once, which its probe must notice; a real fetch and a check; CI only), `door/push_test.go` (token, push, PR and the command, with a fake GitHub API and a local bare repository), `door/limits_test.go` (limits and state), `door/run_test.go` (`run`, with a real child), `door/command_test.go` (`setup`, `fetch` and wrong flags), `door/door_test.go` (each rule with a real bundle that breaks only that one; the rules for texts and paths also by themselves, because `task-done` is to use them without git), `tests/task.sh` (`task-start`, `task-new`, `task-remove` and the plugin), `tests/run.sh` (`origin/main`, `refresh` beside open tasks, `result` with a slug, `tasks`, `close` with a fake server), `tests/opencode.sh` (the real server in macOS' sandbox and login shell; CI only).
