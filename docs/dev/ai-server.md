# AI server (Mac Studio, host `amst`)

Status: **analysis only**. This describes how such a setup would look. Everything evaluates, but none of it has run on real hardware.

A Mac Studio with 256 GB unified memory, run headless 24/7 as a local LLM inference server for Claude Code on the dev machines.

## Architecture

```
dev machine                         amst (headless, nix-darwin)
-----------                         ------------------------------------------------
claude ──ANTHROPIC_BASE_URL──▶ tailscale serve :443 ──▶ LiteLLM :4000 (Anthropic API)
                                                          │  "*" → openai/<model>
                                                          ▼
                                                   mlx_lm.server :8080 (OpenAI API)
                                                          │  Metal, unified memory
                                                          ▼
                                                   ~/.cache/huggingface
```

- **Claude Code speaks the Anthropic Messages API, `mlx_lm.server` speaks the OpenAI API.** Pointing Claude Code straight at MLX does not work. LiteLLM translates between them.
- Both servers listen on loopback only. Only LiteLLM is exposed, through `tailscale serve`, and it requires a master key. `mlx_lm.server` has no authentication and is never exposed.
- **The master key** is generated on the server by the nix-darwin activation (`~/.config/ai-server/litellm-master-key`, mode 600, never in the repo). Clients send it as `ANTHROPIC_AUTH_TOKEN`. Delete the file and run `just switch` to rotate it.
- **Tailnet access:** `tailscale serve` is reachable from every device in the tailnet. Restrict it with an ACL in addition to the key (see step 4 of the setup guide).

## What is where

| File | Contents |
|------|----------|
| `hosts/amst/default.nix` | Host: hostname, memory split, default model |
| `hosts/amst/bootstrap.sh` | Idempotent first-time setup on a fresh Mac |
| `modules/macos/ai-server/default.nix` | `my.aiServer` options: GPU limit, launchd daemons; enables `my.headless`: power, SSH, Tailscale, restart after a freeze, no Spotlight indexing, no automatic macOS updates or diagnostics upload (key-only SSH only once `my.headless.ssh.authorizedKeys` is set) |
| `modules/macos/ai-server/check.sh` | `ai-server-check`: health check from FileVault to an end-to-end API request |
| `modules/home-manager/generic/claude-code/` | Hardened Claude Code settings + PreToolUse hook (imported on `amst` and, through `my.workerHost`, on `ammi`) |
| `modules/home-manager/generic/claude-global.nix` | Claude Code on every host: global `~/.claude/CLAUDE.md`, no attribution in commits and PRs |
| `modules/home-manager/generic/ai-client.nix` | `claude-local` fish function for dev machines (`my.aiClient.url`) |

The step-by-step setup is in [docs/user/ai-server-setup.md](../user/ai-server-setup.md).

## Memory split (256 GB)

| Part | Size |
|------|------|
| macOS + services | ~28 GB (`gpuWiredLimitMb = 233472` → 228 GB for the GPU) |
| Model weights | up to ~180 GB |
| KV cache | the rest; grows with context length |

The default model, `mlx-community/Qwen3-235B-A22B-4bit` (~130 GB), is a placeholder. Check the size of each candidate on Hugging Face and leave room for the KV cache.

## Design decisions

- **MLX comes from PyPI via `uvx`, not nixpkgs.** nixpkgs builds `mlx` with `MLX_BUILD_METAL=false`, because the Metal compiler isn't open source, so it would run on the CPU only. The PyPI wheels include Metal. The version is pinned with `my.aiServer.mlx.version`.
- **LiteLLM comes from nixpkgs.** It is pure Python and needs no Metal.
- **Services are launchd daemons with `UserName`, not user agents.** User agents only start after a GUI login, which never happens on a headless machine.
- **Daemons use nix-darwin's `command`, not `ProgramArguments`.** `command` is wrapped in `/bin/wait4path /nix/store`. With Determinate Nix, `/nix` is a separate APFS volume that mounts after launchd loads the daemons. A daemon that points straight into `/nix/store` can fail at boot and stay down.
- **`uvx --python 3.12` with uv-managed Python only.** Without it, uv may pick Apple's `/usr/bin/python3` (3.9), which current `mlx` and `transformers` don't support.
- **`ThrottleInterval`:** a crashing `mlx_lm.server` restarts at most once a minute, so a model that doesn't fit isn't re-read from disk every 10 seconds.
- **Tailscale runs as nix-darwin's `services.tailscale` (root daemon), not the GUI app.** The GUI app also needs a logged-in user.
- **Power settings use nix-darwin options** (`power.sleep.*`, `power.restartAfterPowerFailure`, `networking.wakeOnLan`) instead of raw `pmset`.
- **There is no `switch-model.sh`.** Rewriting the launchd plist imperatively fights nix-darwin, which overwrites it on the next switch. Two ways to switch models:
  - Permanently: change `my.aiServer.model`, then `just switch`.
  - Several models at once: add one LiteLLM `model_list` entry per model with an explicit `model_name`. Switching through the request's `model` field does **not** work with the `"*"` route: LiteLLM's pattern router keeps `litellm_params.model` when it contains no `*`, so `mlx_lm.server` always gets the configured model (checked in the LiteLLM 1.106.2 source, `pattern_match_deployments.py`).

## Caveats

- **FileVault stays off.** With FileVault on, a Mac that reboots after a power cut stops at the pre-boot unlock screen, and services and SSH stay down until someone types the password at the machine. Unattended recovery wins for this machine. nix-darwin cannot manage FileVault, so make sure it's off during macOS setup (`fdesetup status`). The consequence is that the disk is unencrypted at rest. Whoever has the disk has:
  - the **Tailscale node key** (in tailscaled's state directory): a working device in your tailnet. Mitigate with key expiry on and a tagged node with a restrictive ACL;
  - the **LiteLLM master key**: only useful from inside the tailnet;
  - a **Hugging Face token**, if one is stored in `~/.cache/huggingface/token`. Use one only if gated models require it.

  Keep nothing else long-lived on `amst`: no personal SSH keys that unlock other machines, no cloud credentials. With macOS 26 on Apple silicon, FileVault can be unlocked over SSH from the LAN after a reboot; see the setup guide for the trade-off.
- `amst` imports only `modules/macos` (base) and `ai-server`, not `modules/macos/desktop`: no GUI casks, UI defaults, fonts or App Store apps.
- `uvx` downloads mlx-lm from PyPI on the first start. The model downloads from Hugging Face on the first start or request, which can take a long time for 100+ GB.

## Setup and client

See [docs/user/ai-server-setup.md](../user/ai-server-setup.md): `bootstrap.sh` on the server, `claude-local` on the dev machine.

Alternative: **OpenRouter** offers an Anthropic-compatible endpoint (`ANTHROPIC_BASE_URL=https://openrouter.ai/api`, `ANTHROPIC_AUTH_TOKEN=<key>`, `ANTHROPIC_API_KEY=""`). Prompt caching only works if requests keep going to the same provider. Claude Code can't send OpenRouter's `provider` routing field, so the provider has to be pinned in the OpenRouter account settings. Check the current OpenRouter docs before relying on this.

## Claude Code hardening

`modules/home-manager/generic/claude-code/` sets allow/ask/deny permission lists (read-only tools allowed; edits, commits, pushes, `rm` and `mv` asked; privilege, network and secret access denied). On a worker host the hook decides about `rm` and `mv` instead, see below.

- **PreToolUse hook** (`guard-bash.sh`): permission rules only match the *start* of a command, so the hook also catches denied commands inside chains, substitutions, pipes into interpreters and wrappers. It denies every force push (`--force`, `-f` alone or in a group such as `-fu`, `+ref`, and also `--force-with-lease`), also after git's global options (`git -C <dir> push`). Cases: `tests/guard-bash.cases`, run by `tests/guard-bash.sh`.
- **What the `rm` and `mv` guard is for:** it catches `rm` and `mv` written as a command in any quoting, wrapper or block, by mistake or habit.
  It is no wall against a command that hides its name on purpose: a name put together from variables, escape codes or printed text,
  a script written to a file and run, history expansion, renaming through a variable. Account permissions are the wall for that.
- **`rm` and `mv`** (same hook): it asks before every command that contains one (in any case, since `RM` runs `rm` on a case-insensitive file system), or `find -delete`, unless it can prove that all paths, sources and destination, are strictly below `~/dev/worktrees` after resolving links. Then it answers `allow` if the command consists only of `rm` and `mv`, and gives no decision if there is anything else, so that the rest is judged as usual. Where the ask rules for `rm` and `mv` exist (`askBeforeChanges = true`), they still prompt: an `ask` rule wins over a hook's `allow`. `rm` with a recursive and a force flag stays blocked everywhere, whatever stands between the flags. The blocks for Claude Code settings and secrets see the words without their quotes, too (`mv .en""v x`).
  - Provable: a plain `rm` or `mv` with short options and literal paths (absolute, `~/…`, or relative to the session's directory; quoted is fine), after nothing but simple commands such as `cd`, `ls`, `mkdir` or `git add`.
  - Asks: variables, substitutions, globs, pipes, `&`, subshells, heredocs, `mv -t`, wrappers (`xargs`, `find -exec`, `env`, also `env -S"rm …"`, `/bin/rm`), a name directly behind an expansion or a closed descriptor (`"$x"rm`, `>&-rm`), a relative path after a `cd`, and an `rm` or `mv` after a command that could change where a path leads (`ln`, an earlier `mv`, a build). For fewer prompts, run `rm` and `mv` as calls of their own.
  - Also asks inside the directory: a path with a `.claude` or `.git` component in any case, a source directory with a `.claude` anywhere in it (searched for at most 5 seconds), and the session's working directory or a parent of it.
  - The hook gives no decision only for a command it has read to its end. It asks at the first construct it does not fully understand, even if `rm` or `mv` is only mentioned as text: `$(…)`, backticks, arithmetic, `$'…'`, `$"…"`, heredocs and here-strings, comments, unbalanced quotes, a `${…}` other than a plain `${name}` or `${name:-word}`, a continuation line without a blank before the backslash, an unquoted `}` (zsh ends a block there even without a `;`, and a command can follow at once), and a command that contains the word `function`, `alias` or `hash`, or sets an entry of zsh's or bash's tables for them (`aliases[…]`, `BASH_CMDS[…]`), unless the word is an argument of `echo`, `printf`, `grep`, `rg`, `git`, `gh` or `docker`. A readable `rm` with both flags behind such a construct is still blocked.
  - Text is not a command: commit messages, `gh pr` texts, `grep` patterns, `git rm`, `git mv` and `docker rm` do not ask. Searches that start a program (`rg --pre`, `git grep -O`), `printf -v`, and `echo` or `printf` into a pipe, also one behind the `if` or loop around them, do.
  - The hook leaves early only if every `rm` and `mv` has a form named as harmless in the script: part of a longer literal word or a variable's name (`format`, `$form`), or next to a dot or dash or before a slash (`rm.md`, `--rm`). All others go to the parser.
  - A command that mentions `rm` or `mv` and is longer than 10,000 characters asks without being parsed. Pass long texts as a file (`gh pr create --body-file`).
  - It fails closed: bad input, a missing `jq` or a crash blocks the command, a missing `realpath` or cwd asks, and `onFailure = "block"` (Claude Code 2.1.295 or later) covers a hook that cannot start or times out.
- **Claude Code settings**: a project's `.claude/settings.json` or `.claude/settings.local.json` takes precedence over the user settings and could switch the hook off (`disableAllHooks`). `Edit(//**/…)` deny rules block the file tools at any depth (they cover `Write` too); the hook blocks redirects, `tee`, `cp`, `mv`, `ln`, `install` and `rsync` that name such a file.
- **Worker host** (`my.claudeCode.askBeforeChanges = false`, set by `modules/macos/worker-host`): the `ask` list is empty, because an unattended worker hangs at a prompt; the hook still asks before `rm` and `mv` outside `~/dev/worktrees`. An `ask` rule or a hook's `ask` prompts in auto mode too (in `dontAsk` mode it denies the call instead); without one, the default mode still asks before edits, commits and pushes, so a worker runs with `--permission-mode auto`.

Limits: the hook is regex-based defense in depth, not a sandbox. What hides its name on purpose gets past it (see above; also Base64), and so do git aliases, a `cd .claude` before a write to `settings.json`, and a repository that already ships such settings. For real isolation, also turn on Claude Code's sandbox (`sandbox.enabled`).

`mutableSettings = true` merges these keys into the existing `~/.claude/settings.json` instead of replacing it with a read-only symlink. The declared permission arrays replace the existing ones, so an entry removed here is gone from the live file after the next switch.

`modules/home-manager/generic/claude-global.nix`, which every host imports, enables `programs.claude-code` (no package, `mutableSettings`) and provides the global `~/.claude/CLAUDE.md` (worktree rules). It also sets `attribution` (`commit` and `pr` to `""`, `sessionUrl` to `false`), so Claude Code adds no `Co-Authored-By` or `Claude-Session` trailer to commits and no footer to PR descriptions, as `CLAUDE.md` requires; the object form, because older Claude Code versions reject `attribution = false` and skip the whole settings file. With `mutableSettings` only these keys are merged, so the dev machines keep their own permissions, apart from the [read denials](#read-denials). On the first switch an existing unmanaged file is moved to `CLAUDE.md.backup` on macOS (`home-manager.backupFileExtension`); standalone `home-manager switch` on Linux has no backup extension and stops instead, so move the file aside first.

### Read denials

`modules/home-manager/generic/claude-read-denials.nix`, on every host: `Read` deny rules for `~/.ssh`, `~/.config/sops`, `~/.config/gh`, the browser profiles (Firefox, Chromium, Chrome, Brave, Safari; Linux and macOS places) and the credentials in `~/.config/fanin`. There only files named `*.env*`, `*token*` or `*secret*` and `mcp.json` (run tokens) are denied: the YAML files hold no secrets by design, and an orchestrator reads `projects/*.yaml`. A `token_file` with another name is not covered. `~/.ssh` is denied as a whole: a rule cannot take `config` and `known_hosts` out of a blocked directory.

Until this module, the dev machines (such as `coolermaster`) got no permission rules from here at all, because only `attribution` was declared for them. Declaring the list in `programs.claude-code.settings` would replace the one a host has of its own. So an activation step after Home Manager's own adds only the missing rules to `permissions.deny`; everything else in `~/.claude/settings.json` stays (hooks, model, `autoMode`, own rules). A rule removed here later stays in the file on these hosts until you delete it by hand. Test: `tests/read-denials.sh`, in CI with the steps built for `coolermaster`.

What the rules do, from [Claude Code's docs](https://code.claude.com/docs/en/permissions) and a headless run of 2.1.352 with harmless files:

| Access | Denied? |
|--------|---------|
| `Read`, and `Edit`/`Write` on the same path | Yes |
| `Grep`, `Glob` | Yes, the files are left out of the results; best effort according to the docs |
| `cat`, `head`, `tail`, `sed` and redirects that name the file, in Bash | Yes, when Claude Code can parse the command |
| `grep -r` over a parent directory, in Bash | **No**, it printed the denied files |
| A script or program that opens the file itself (Python, Node, `gh`, `ssh`) | **No** |
| `claude -p` and every permission mode, `bypassPermissions` too | Same as above: deny rules always apply |

So this is no wall. It stops a read by mistake or habit, not a command that wants the file; separate accounts or Claude Code's sandbox do that. With the sandbox on, the `Read` rules also apply to its commands, so `gh` finds no login in it.

### Where the hardening applies

The module is imported **only on `amst` and `ammi`** (the latter through `modules/macos/worker-host`). On the dev machines it would replace the current permissions and block `curl`/`wget`. Only import it there deliberately.
