# AI server (Mac Studio, host `amst`)

A headless Mac Studio with 256 GB unified memory. It serves every local model on the LAN: the coding model, the review model, the chat model and embeddinggemma. The Mac mini `ammi` did that before, with the same modules.

| Step | State |
|------|-------|
| Ollama with the coding model, the review model, the chat model and embeddinggemma, reached over the LAN | This configuration |
| ComfyUI for images, used by other programs through its API | This configuration |
| A second engine for a local coding model (oMLX is the candidate) | Later; it takes the memory of one of the large Ollama models, disk is kept free for it |
| `my.aiServer`: MLX behind LiteLLM, exposed through Tailscale | [Parked](#parked-myaiserver) |

Setup and operation: [docs/user/ai-server-setup.md](../user/ai-server-setup.md). Ollama, its allowlist, the memory watcher and the host metrics work as on ammi: [docs/user/ammi.md](../user/ammi.md#ollama). ComfyUI: [docs/user/comfyui.md](../user/comfyui.md).

## Memory plan (256 GB)

`my.headless.gpuWiredLimitMb` is a ceiling for what the GPU may wire, not a reservation. In GiB:

| Part | Size | Where it comes from |
|------|------|---------------------|
| Four loaded Ollama models | 182 | `maxLoadedModels = 4`, sizes from `/api/ps` in use: the coding model `qwen3.8-flash-next:125b-a6b-nvfp4` 77, the review model `mistral-5-nano:95b-a7b-nvfp4` 87, the chat model 17, embeddinggemma under 1. With a limit of three, an embedding call would evict one of the others |
| ComfyUI | 24 | Measured on `amst` with Z-Image-Turbo: 21 GB after the first image, 24 GB (22.4 GiB) after the second |
| Spare | 18 | A model can pass its limit while requests run, and MLX needs a workspace per engine |
| **GPU limit** | **224** | 229376 MiB |
| macOS and everything else | 32 | At least 24 for macOS, the rest for the second engine's processes and agent sessions |
| **Total** | **256** | |

The table holds the models as loaded, not their peak. Long prompts took the coding model to 106 GiB (114 GB), and the chat model may grow to 40 (the memory watcher's limit). With all four models and ComfyUI loaded, either peak alone passes the GPU limit (235 and 229 of 224); both together pass it without ComfyUI too (234). Before a run with long prompts, free the review model (`ollama stop mistral-5-nano:95b-a7b-nvfp4`) and send it no requests meanwhile, since the next one loads it again. The second engine has no room beside four models; it needs one of the large ones gone.

The coding model's tag sets `num_ctx 262144`, which overrides `contextLength`, so the server window stays at 262144. Its clients in `my.agentAccount.models` are limited to 131072 tokens to keep prompts and with them the caches smaller; how much memory that saves is not measured yet.

`keepAlive = "1h"` unloads a model that had no request for an hour, which also drops its prompt cache: the next request waits for the load and reads its whole prompt again. The budget above assumes that none is unloaded. While the chat model is unloaded, `ollama-memory-watch` logs "no runner" once and leaves it alone.

The two parallel requests per model are for a background job beside a chat. Two long conversations need about 8 GB on top of the model (calculated from ammi's 4 GB for one 55k-token prompt), which the watcher's limit covers. These two figures are not measured on `amst`.

Nothing enforces ComfyUI's share: it has no limit of its own on a Mac, and it keeps its models loaded when idle, see [below](#comfyui).

Disk: the chat model takes about 17 GB in `~/.ollama/models`, ComfyUI's models about 29 GB in `/var/lib/comfyui/models`. The bootstrap script downloads only the chat model; the rest of the disk stays free for the second engine's models.

## Design decisions

- **LAN, no Tailscale**, like ammi: the clients are on the LAN, and a pf allowlist guards the port because Ollama has no authentication. The allowed addresses are only on the Mac, never in this public repo.
- **No cloud models:** every Ollama server in this repo (`amst`, ammi, coolermaster) starts with `OLLAMA_NO_CLOUD=1`, so a request that names a cloud model gets a 403 instead of being forwarded to ollama.com; local models and pulls work as before. After a switch and a restart of Ollama, `curl -s http://127.0.0.1:11434/api/status` on the host must show `"cloud":{"disabled":true,"source":"env"}`.
- **One list of SSH keys** for ammi and `amst`: `modules/macos/headless/authorized-keys.nix`.
- **One minimal Dock** on ammi and `amst`, set in `modules/macos/headless`: it hides automatically and holds Finder, Safari, System Settings, Terminal and Activity Monitor. A switch replaces apps pinned by hand.
- **`bootstrap.sh` checks the SSH keys before the switch**, because the switch turns off passwords and `~/.ssh/authorized_keys`. It stops if a key that can log in now is not in the configuration, or if it runs over SSH without any key installed.
- **FileVault stays off.** Otherwise a Mac that reboots after a power cut stops at the unlock screen, with services and SSH down. The disk is therefore not encrypted: keep no SSH keys that unlock other machines and no cloud credentials on `amst`.
- `hosts/amst/tests/bootstrap.sh` runs the script against fake commands, in CI also with macOS' bash 3.2.

## Metrics

`my.ollama.metrics` ([metrics.py](../../modules/macos/ollama/metrics.py)) writes a node_exporter textfile from `/api/ps`, the system and Ollama's log, read incrementally, so nothing sits in the request path and no port opens. Only known log lines are matched, and only counters, model names and client names are kept, no address or prompt. macmon comes from Homebrew: nixpkgs' 0.11.0 reports the chip's power as the system's on a Mac Studio with macOS 27 (fixed in 0.12.1). A dashboard in another repo reads these names; all carry `engine="ollama"`.

| Metric | Labels |
|--------|--------|
| `llm_metrics_api_up`, `llm_metrics_macmon_up`, `llm_metrics_last_success_timestamp_seconds` | |
| `llm_model_loaded`, `llm_model_memory_bytes`, `llm_model_context_tokens` | `model` |
| `llm_host_memory_pressure` (0 normal, 1 warning, 2 critical) | |
| `llm_host_gpu_usage_ratio`, `llm_host_gpu_power_watts`, `llm_host_system_power_watts`, `llm_host_gpu_temperature_celsius` | |
| `llm_requests_total` | `client`, `status` (`2xx`, `4xx`, `5xx`) |
| `llm_request_duration_seconds` (histogram) | |
| `llm_embedding_requests_total` | `client` |
| `llm_prompt_tokens_total` | `source` (`cached`, `computed`) |
| `llm_model_starts_total`, `llm_model_last_load_seconds`, `llm_model_crash_restarts_total` | `model` |

## ComfyUI

`modules/macos/comfyui` runs nixpkgs' `comfyui` as a launchd daemon.

- **An account of its own, `_comfyui`,** instead of the admin account Ollama runs under. ComfyUI has no login and reads model files and uploads from others; this way a flaw in it reaches its own directory, not the admin's home. The account has no shell and no password. ComfyUI has run on `amst`'s GPU, but not yet as this account's daemon; `comfyui-check` fails if the daemon does not get the GPU.
- **The filter first:** it shares the allowlist module with Ollama and starts only once its own pf anchor is loaded. `allowedClientsFile` has no default, so the module does not evaluate without one.
- **`--offline` and `--disable-all-custom-nodes`:** no partner nodes, no custom nodes, and the web interface loads nothing from the internet. ComfyUI-Manager is off unless asked for. `--offline` is no network block for the server process.
- **`--cache-classic`:** keeps the results of the last workflow only. The default cache grows until the Mac is short of memory, which would hit Ollama.
- **Models are fetched by hand** (`comfyui-models`), like Ollama's: a switch should not start a download of 29 GB in the background, and an error is seen at once. They are not in the nix store: they would sit in it a second time during the download and be fetched again after a garbage collection.
- **Gap: idle memory.** ComfyUI has no setting that unloads models after a while, only the call `POST /free`. A client can send it after an image; there is no watcher for it here.

Measured on `amst` with ComfyUI 0.45.4 and Z-Image-Turbo (bf16), 1024x1024, 9 steps, two Ollama models loaded beside it: 30 seconds for the first image including the model load, 7 for the next.

Licences: Z-Image-Turbo and FLUX.2 klein 4B are Apache-2.0. The FLUX.2 VAE comes from `Comfy-Org/flux2-dev`, the file ComfyUI's klein workflow names. That repository is labelled non-commercial because of the dev model in it; the VAE itself is released under Apache-2.0 ([Black Forest Labs](https://github.com/black-forest-labs/flux2#flux2-autoencoder)).

FLUX.2 klein 4B is not measured on `amst` yet. Its files are smaller, 16 GB with the shared text encoder against 21 GB for Z-Image-Turbo, so it should fit the same share of the memory plan; reference pictures and a change from one model to the other can add to that.

Tests: `modules/macos/comfyui/tests`, against fake commands.

## Parked: `my.aiServer`

`modules/macos/ai-server` runs `mlx_lm.server` behind LiteLLM, which translates Claude Code's Anthropic API, and exposes it through `tailscale serve`. It is off because the first step should be small and proven: this stack has never run on hardware, its model would have been a download of over 100 GB, and it adds Tailscale and a master key that the LAN clients do not need. The engine for the coding trial will probably replace it, since oMLX speaks the Anthropic API itself.

The module stays in the repo, with its check (`ai-server-check`) and the client function `claude-local` (`modules/home-manager/generic/ai-client.nix`). CI evaluates it switched on (`modules/macos/ai-server/tests/amst-on.nix`). What to know before turning it on:

- **Its memory does not fit beside the plan above.** Choose the model and the GPU limit anew.
- **MLX comes from PyPI via `uvx`, not nixpkgs.** nixpkgs builds `mlx` with `MLX_BUILD_METAL=false`, because the Metal compiler isn't open source, so it would run on the CPU only.
- **`uvx --python 3.12` with uv-managed Python only.** Otherwise uv may pick Apple's Python 3.9, which is too old for `mlx`.
- **Daemons use nix-darwin's `command`, not `ProgramArguments`:** `command` waits for the `/nix` volume, which mounts after launchd loads the daemons.
- **LiteLLM's `"*"` route always serves the configured model**, whatever the request's `model` field says. For several models, add one `model_list` entry each.
- **Access:** `tailscale up` and `tailscale serve --bg <proxy port>` by hand, and an ACL for the tailnet. The activation creates the master key in `~/.config/ai-server/litellm-master-key`; `claude-local` reads its copy from `~/.config/ai-client/token`.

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
