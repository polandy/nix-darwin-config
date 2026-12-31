# OpenCode server in the agent account

Design of `my.agentAccount.opencode` (`modules/macos/agent-account`). Use and setup: [ammi.md](../user/ammi.md#opencode).

```
browser or app -> reverse proxy (HTTPS) -> :47200 agent-opencode-in -> 127.0.0.1:47110 opencode serve -> 127.0.0.1:47101 model forward
                                           _agent-proxy                 agent, in the sandbox            _agent-proxy
```

| Job | Account | What |
|-----|---------|------|
| `agent-opencode` | `agent` | `agent-run serve`: checks, then `opencode serve` on loopback port 47110 in the sandbox `~/opencode` |
| `agent-opencode-in` | `_agent-proxy` | `agent-proxy -server`: listens on port 47200, passes to that one loopback port |
| `agent-opencode-pf` | root | `my.pfAllowlist`: port 47200 only from `/etc/agent-account/opencode-clients` |

**Start.** `agent-run serve` refuses, and launchd tries again every 30 seconds, unless: the pf marker of `agent-egress` is younger than 5 minutes (the same condition as a login); the password file is there, not empty, not readable for everyone and not writable for `agent`; every probe of the sandbox passes; both shells below find `task-new`. When pf falls, `agent-egress` ends all processes of the account, and the marker keeps the server down until the rule stands.

**Shells.** opencode (2.5.1) runs commands with `zsh -c` and a project's start command with `bash -lc`. Both read nix-darwin's files in `/etc`, which would replace `PATH` and set the workers' limits: `agent-run` sets `__NIX_DARWIN_SET_ENVIRONMENT_DONE` against that. In `bash -lc` macOS' `path_helper` still puts the system's directories first; a file in the Nix store, as `BASH_ENV`, puts the sandbox's back in front. Nothing of this is in the server's home, which the agent can change.

**Port 47200** is open only while the marker of `agent-opencode-in-pf` is younger than 10 minutes and names at least one client (the job removes it when pf refuses the rules), and both password files are as they were at the start; checked before listening and every 30 seconds.

**Two passwords**, because a process of the same account can always get the server's: by ending it, listening on 47110 and reading what clients send. On Linux its first environment shows it too; on macOS that was not shown.

- *Way in*: `/etc/agent-account/way-in-password`, `root:_agent-proxy` 640; the forward refuses it when its group is the agent's. The forward checks it before anything else and passes nothing on without it, not even the page. It then sets a session cookie of its own (`__Host-`, `HttpOnly`, 30 days, signed with a key from that password), replaces `Authorization` with the server's password and drops every cookie, both ways, and the trailers of an answer. So neither password nor session enters the sandbox.
- *Server*: `/etc/agent-account/opencode-password`, `root:agent` 640; the forward reads it as a member of the group `agent`. It keeps out other local accounts. `agent-run` reads it outside the sandbox, which cannot open that directory, and passes it through a pipe: never in arguments, never logged. `serve --stdio` takes it out of the environment that tools inherit; it ends with its stdin, so that is a pipe which the process itself holds open. The server's output goes to a file inside the sandbox: a log outside would be one that the agent can write.

**Config.** One directory in the Nix store, generated from `my.agentAccount.models`, as `OPENCODE_CONFIG_DIR`, which replaces `~/.config/opencode` (tried with 2.5.1); `~/.agents/skills` still loads, also while the server runs, and `agent-run serve` empties it at each start. The id of a model is its alias, its display name the exact name on the model server. `OPENCODE_CONFIG_PROJECT_DISABLE` drops `opencode.json`, `.opencode` and plugins of a clone, and its `AGENTS.md` too, so the directory has an `AGENTS.md` that says to read it. Permissions allow everything: the sandbox and pf are the wall, not the config.

**No file watcher** (`OPENCODE_DISABLE_FILEWATCHER`). The sandbox refuses macOS' file events, so every watch of a directory failed. After such a failure the native module (`@parcel/watcher` 2.5.1) calls into the JavaScript engine from a wrong thread; if the server throws at that moment, it dies with `RELEASE_ASSERT(exception)` in `genericUnwind`. A session's move starts such watches. Lost with it: the page does not notice by itself that a file or the branch changed outside of opencode.

**Web.** `agent-research` (`agent-proxy -refused-names`, account `_agent-proxy`) is an MCP server on 47102, plain JSON answers without sessions. In the config it is `mcp.servers.web`, with `codemode = false`, so the model gets `web_search` and `web_read` as tools of their own. opencode's `webfetch` and `websearch` are denied, which takes them off the model's list. The account may connect anywhere, before and after: pf does not limit it, each of its programs does. Text is taken from HTML token by token, without a tree, so nesting costs nothing. Use and limits: [ammi.md](../user/ammi.md#web-research).

**Projects.** `agent-run new opencode/<project>` clones into `~/opencode/projects/<project>`. The agent is at work meanwhile, so `agent-run` enters and writes `projects` only inside the sandbox. The base commit is in `base-commits`, which the sandbox cannot write. Several tasks of a project at once: [agent-tasks.md](agent-tasks.md).

What the agent could try:

| Try | Refused by |
|-----|------------|
| Another local account takes 47110 while the server is down, and gets the server's password | Not refused; the other accounts here are the owner's own and the workers', and the password opens only this server, only on this Mac |
| A process of another task of `agent` takes 47110 while the server is down | Not refused; the same as the agent taking it, see above |
| Read or plant cookies of sibling sites, such as a single sign-on's on the parent domain | The forward passes no cookie in either direction. Not refused: a script in a page of the agent can read parent-domain cookies that are not `HttpOnly`, and set new ones |
| Rewrite its config, or loosen it from a clone | Nix store; project config off |
| Read the way in's password | It never enters the account or the sandbox; `tests/opencode.sh` tries a replaced server. Not refused: a page of the agent that asks for it, so it belongs only in the browser's own dialog |
| Read the server's password | The sandbox denies the file, tools do not get the variable. Not a wall, see above |
| Serve without a password after ending the server | Not refused. pf still admits only the reverse proxy, and behind the port is only the agent's own sandbox |
| Use 47200 as a way out | pf: outside 47100 to 47199, so closed to `agent`; the forward's target is fixed and is the agent itself |
| Reach the home through the research service: numbers, own names, names that lead inside or to its public address, redirects, a second DNS answer | Only full names; `refused-names` and the public addresses of these names, asked of a public resolver over HTTPS; each address is checked where it is dialled, own networks included; the same for every redirect |
| Send data out in a query or an address | Not refused: logged and limited in number and length |
| Follow what a page says | Not refused: answers are marked, and `AGENTS.md` and the server's instructions say that they are information |
| Relay, sharing, updates, telemetry, push | pf and the sandbox: no direct internet. The config turns sharing, updates and automations off, too |
| Send data out through the owner's browser: images or scripts in an answer or a mockup | The forward adds a Content-Security-Policy to every answer: only the same origin. opencode's own allows images and connections to anywhere. It drops headers that report or connect elsewhere, and refuses service workers, which would answer later pages without that policy |
| Use another site in the owner's browser | The forward refuses an `Origin` that is not its own `Host`, and `null` for everything but reading, so for WebSockets too; opencode alone trusts a few others |
| The same through a link that the owner opens, a page that navigates away, WebRTC, or looking up names (`dns-prefetch`) | Not refused; in the docs |
| Listen on 47200 while the forward is down | The sandbox: nobody in it may listen on 47200. A probe tries it. (Other ports it may open on every address, macOS counts `0.0.0.0` as `localhost`) |
| Survive as a leftover process, or occupy 47110 | Same sandbox; the server does not start and `serve.log` says so |
