# ammi: headless Mac mini

Mac mini M2 Pro, 32 GB, reached over SSH on the LAN (from outside through WireGuard). Runs Ollama for the nuc (Paperless, Open WebUI) over the LAN, and one coding worker beside it.

| Module | What it does |
|--------|--------------|
| `modules/macos/headless` | Never sleeps, restarts after power failure/freeze, Wake-on-LAN, SSH key-only login with keys from the repo, Screen Sharing, GPU memory limit, no Spotlight indexing, no automatic macOS updates or diagnostics upload. Power Nap off and other `pmset` values declared, `privateHome` (home directory mode 700: other local accounts and file sharing lose access; Ollama runs as `andy`). Also used by `amst` (Power Nap off there too) |
| `modules/macos/ollama` | Ollama from Homebrew (built with MLX/Metal) as a boot daemon: tuning knobs, a pf allowlist for the port, log rotation, `ollama-check`, a memory watcher for the chat model ([Memory watcher](#memory-watcher)) |
| `modules/home-manager/generic/local-coding.nix` | opencode for `andy`, wired to the local Ollama and its default model, no cloud providers |
| `pkgs/herdr-core.nix` | herdr-core (`hc`) pinned to the nuc's version, so the nuc and the herdr apps reach ammi as a machine ([herdr-core](#herdr-core)) |
| `modules/macos/worker-host` | What one coding worker (Claude Code) needs beside Ollama: toolchains, PATH, limits, `worker-check` ([Worker host](#worker-host)) |
| `modules/macos/nxnative` | Build toolchain for nxnative (Switch games as native Mac apps): Xcode selection, Metal toolchain, Python venv, repo checkout ([nxnative.md](./nxnative.md)) |

## Setup from scratch

### 1. On the Mac (screen + keyboard)

Setup assistant: admin user `andy`, no Apple ID needed. Then:

```bash
sudo fdesetup disable          # otherwise a reboot stops at the unlock screen
fdesetup status                # wait for "FileVault is Off."
```

System Settings → General → Sharing → **Remote Login** on, only for `andy`.

### 2. SSH key of the client

On the client (e.g. nuc), create a key if there is none, then test the login with the password:

```bash
ssh-keygen -t ed25519 -C "andy@$(hostname -s)"
ssh andy@<ip> hostname
```

Add the client's public key to `my.headless.ssh.authorizedKeys` in `hosts/ammi/default.nix`. After the first switch only these keys work; `~/.ssh/authorized_keys` and passwords are ignored. Keep the console session open until the `sshd -T` check in step 6 passes.

### 3. Nix, GitHub key, repo

On ammi (over SSH from now on):

```bash
curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix | sh -s -- install --no-confirm

ssh-keygen -t ed25519 -C andy@ammi      # add ~/.ssh/id_ed25519.pub to GitHub
ssh -T git@github.com

git clone git@github.com:polandy/nix-darwin-config.git ~/nix-darwin-config
```

Homebrew must be installed already (it brings git with the Command Line Tools): see the main README.

### 4. First switch

```bash
cd ~/nix-darwin-config
sudo /nix/var/nix/profiles/default/bin/nix run --inputs-from . nix-darwin -- switch --flake .#ammi
```

This sets the hostname to `ammi`. Later updates: `git pull && just switch`.

The coding worker needs logins and toolchains that the switch does not set up: [Steps only you can do](#steps-only-you-can-do), after step 6.

### 5. Ollama allowlist

The addresses that may reach Ollama live only on ammi, not in this public repo. One IPv4 address or CIDR per line, `#` starts a comment; the file and `/etc/ollama` must be owned by root and writable only by root:

```bash
sudo mkdir -p /etc/ollama
echo '<nuc-ip>   # Paperless, Open WebUI' | sudo tee /etc/ollama/allowed-clients
sudo chmod 644 /etc/ollama/allowed-clients
sudo launchctl kickstart system/org.nixos.ollama-pf   # applies it now instead of within 5 minutes
```

### 6. Check

```bash
sudo sshd -T | grep -iE 'passwordauth|kbdinteractive|permitroot|allowusers'   # all "no", AllowUsers andy
ssh -o PubkeyAuthentication=no andy@ammi.local       # from a client: Permission denied (publickey)
pmset -g | grep -E ' (sleep|autorestart|womp|powernap) '   # 0, 1, 1, 0
ls -ld ~                                             # drwx------
sysctl iogpu.wired_limit_mb                          # 26624
nc -z 127.0.0.1 5900 && echo screen sharing ok
ollama-check --load                                  # Ollama, see below
```

## Operation

| Task | How |
|------|-----|
| Apply config | `just switch` |
| Upgrade Homebrew packages (Ollama) | `just upgrade`, then `sudo launchctl kickstart -k system/org.nixos.ollama` |
| Screen Sharing from iPad | Free: **RealVNC Viewer** → `ammi.local` (over WireGuard: the IP), user `andy` + macOS password. Paid: **Screens 5** (Apple's High Performance mode, virtual displays). Without a monitor, an HDMI dummy plug gives a proper resolution. Log out afterwards so GUI agents stop |
| Change GPU memory split | `my.headless.gpuWiredLimitMb` in `default.nix`, then `just switch` |
| Add an SSH client | Add its public key to `my.headless.ssh.authorizedKeys`, then `just switch` |
| Check the worker setup | `worker-check` ([Worker host](#worker-host)) |
| Planned reboot | `sudo shutdown -r now` |
| Update herdr-core | Bump `version` and `hash` in `pkgs/herdr-core.nix` together with the nuc, then `just switch` ([herdr-core](#herdr-core)) |

## herdr-core

The herdr apps (iOS, Android) connect to the nuc's `hc`, which reaches ammi over SSH as `andy` with the nuc key from `my.headless.ssh.authorizedKeys` and starts `herdr-core connect` there. `pkgs/herdr-core.nix` installs the upstream release binary (`macos-aarch64`, signed and notarized, left unpatched) into `/run/current-system/sw/bin`, which is on the PATH of non-interactive SSH commands; Homebrew's `herdr` formula has no herdr-core. Only the plain executable is installed, as upstream does outside the home folder; the bundled `Herdr Core.app` (macOS privacy prompts under its own name) is left out.

Keep the version equal to the nuc's (`system/nuc/herdr-core.nix` in the nixos repo). `hc update` cannot replace a store path: to update, take `sha256` of the `macos-aarch64` target from `https://releases.herdr.dev/core/<version>/manifest.json`, convert it with `nix hash convert --hash-algo sha256 --to sri <hex>`, set `version` and `hash`, then `just switch`.

Register ammi once on the nuc and check it:

```bash
hc machine add andy@<ammi-ip> --name ammi   # on the nuc
hc machine ls                               # ammi: "state":"connected", same version as the nuc
```

## Worker host

`my.workerHost` (`modules/macos/worker-host`) lets ammi run **one** coding worker, a Claude Code session, beside Ollama. Ollama has priority: other services use it, and nothing here changes its settings.

What it sets up for `andy`:

- **Claude Code**: the Homebrew cask every Mac here gets, with the permission lists and the guard hook of `modules/home-manager/generic/claude-code` (as on `amst`) and the global `CLAUDE.md`. Here the lists do not ask before file edits, `git commit` and `git push` (`my.claudeCode.askBeforeChanges = false`); `rm` and `mv` still ask, and `curl` and `wget` are denied. Start a worker with `--permission-mode auto`: in the default mode Claude Code asks before edits, commits and pushes even without an `ask` rule. The next `just switch` also drops the old entries from an existing `~/.claude/settings.json`.
- **Toolchains** through mise: Go 1.27, Node 24, bun 1.4 and golangci-lint 2.12 by default. A project's own pin wins (`mise.toml`, `go.mod`, `.node-version`, `packageManager` in `package.json`) and is downloaded on first use. No `mise trust` is needed below `~/dev` and `~/.worktrees`: both are in mise's `trusted_config_paths`, because mise otherwise refuses a `mise.toml` with `[env]`, and no one is there to answer for a worker. Such a file can run commands, so clone only your own repos there. mise verifies GitHub artifact attestations on install; the nixpkgs build cannot do that on macOS (its TLS library stops at TLS 1.2, Sigstore requires 1.3), so every Mac here gets `pkgs/mise-rustls.nix`: the nixpkgs version with the official release's TLS, compiled on the Mac by `just switch` (about 7 minutes) after a flake update that changes mise or its build inputs. From mise 2026.12.2 on it is the plain nixpkgs package again, and the file can go.
- `shellcheck`, `gitleaks`, `gh`, `jq`, and a current bash, make, grep and awk (macOS ships bash 3.2 and make 3.81).
- **PATH** in `/etc/zshenv` and fish's `config.fish`, so `ssh ammi <command>` and `hc run --on ammi <command>` find all of it, not only a login shell.
- `~/dev` and `~/dev/worktrees`.

### Limits

| Setting | Value | Why |
|---------|-------|-----|
| Workers | 1 | See the memory plan below. Not enforced; `worker-check` fails when a second Claude session runs |
| `GOMAXPROCS` | 4 | Parallel compile and test processes of Go |
| `GOMEMLIMIT` | 2048MiB | Per Go process, soft: the garbage collector works harder near it |
| `NODE_OPTIONS` | `--max-old-space-size=3072` | Per Node process; Node aborts above it. bun ignores it |
| `VITEST_MAX_WORKERS` | 4 | Parallel vitest workers |
| `nice` | 10 | Claude Code and everything it starts give way to Ollama's CPU work |

Memory plan: a worker may take about **4 GB**. A 55k-token prompt leaves 27% of the 32 GB free ([Settings](#settings-hostsammidefaultnix)), about 8.6 GB. At the memory watcher's limit (24 GiB for the chat model, 0.7 GB for embeddinggemma) about 7 GB remain for macOS and the worker together. Measured on the Linux worker host: a Claude session 0.3 GB, fanin's `go vet` and race build with these limits 0.9 GB, the type checks of JIT-Pack and glissando 1.7 and 1.5 GB, glissando's eslint 2.1 GB. So run one heavy step at a time.

macOS has no hard memory limit per process tree that a user can set, so the plan is a rule, not a guarantee. CI checks on macOS that Go and Node take their limits and that child processes inherit the priority.

There is **no container runtime**: Docker on macOS needs a Linux VM with a fixed share of memory, which is not there beside the models.

### What runs here

Taken from the projects' scripts and CI, not yet tried on ammi. Everything in the last column stays in CI.

| Project | On ammi | Only in CI |
|---------|---------|------------|
| fanin | `nix develop`, then `make ci` (its dev shell supports macOS) | Integration tests tagged `linux`, the render check (browser) |
| skipper-cd | `make test lint ui-unit ui-fmt ui-lint` (its dev shell is Linux-only) | `e2e-ui` (Playwright), `docker-build`, `govulncheck`, workflow lint, docs |
| JIT-Pack | `make ci` | `e2e` and `visual` (Playwright), `docker-build` |
| Stella | `bun run check`, `lint`, `test` | `test:e2e` (Playwright in Docker), the image |
| glissando | The steps of `scripts/verify.sh` one by one; `npm run verify` starts them all at once, too much for the memory plan | Browser tests and e2e, object kernels and workflow lint (Docker), the image |
| honeycomb | `npx eslint`, `npx vue-tsc`, `npx vitest run`, `npx vite build` | `scripts/verify.sh` as a whole: PHP checks without a local PHP, Nextcloud and Playwright need Docker |

### Steps only you can do

Logins are never automated or copied from another host. In an SSH session on ammi, outside herdr:

1. `cd ~/nix-darwin-config && git pull && just switch` (asks for the sudo password).
2. Log in again, then `cd ~ && mise install` downloads the toolchains.
3. `claude auth login`
4. `gh auth login`, also when `worker-check` reports an invalid token.
5. Git identity and commit signing come from `hosts/ammi/home.nix`. The key `~/.ssh/id_ed25519` must be on GitHub as authentication **and** signing key. If it has a passphrase, workers can sign only through an agent that the hc core knows: `ssh-add` it before step 6, in the same session.
6. `hc server restart --fresh`: a running herdr-core keeps the PATH and limits it was started with, also across a switch. Running programs go on.
7. `worker-check`

macOS keeps logins in the keychain, which can be locked in an SSH session. If step 3 or 4 does not last, run `security unlock-keychain` first.

### Check

```bash
worker-check                  # on ammi
ssh ammi worker-check         # as the orchestrator reaches it
```

It runs the login and signing checks through `hc exec`, with the environment a worker gets, so a key or token that only your shell has does not count. It changes nothing (it starts the hc core if none runs) and prints `ok` or the missing step for each point: PATH, limits, toolchains, directories, `CLAUDE.md` and guard hook, the `claude` and `gh` logins, signing, GitHub over SSH, whether `hc` starts the right `claude` with the current limits, and the number of Claude sessions. It exits 1 if a point fails.

Off: `my.workerHost.enable = false` in `hosts/ammi/default.nix`, then `just switch`.

## Ollama

The API has no authentication, so `my.ollama.allowedClientsFile` limits port 11434 to the hosts in `/etc/ollama/allowed-clients` (setup step 5): a pf anchor (`com.apple/ollama`, a sub-anchor the stock `/etc/pf.conf` evaluates, rebuilt from the file every 5 minutes by `org.nixos.ollama-pf`) passes loopback and the listed IPv4 addresses and answers everyone else with a TCP reset. Clients must use ammi's IPv4 address; IPv6 is refused. A missing or empty file, or one not owned by root, leaves loopback only; invalid lines are skipped. Ollama starts only after the anchor has loaded (`/var/run/ollama-pf.loaded`, cleared at boot, holds the number of entries), and `ollama-check` fails if the loader has not succeeded in the last 10 minutes or allowed no client.

### Settings (`hosts/ammi/default.nix`)

| Option | ammi | Why |
|--------|------|-----|
| `my.headless.gpuWiredLimitMb` | 26624 | A ~17 GB model plus KV cache and the 4 GB MLX workspace; 6 GB stays for macOS. Up to ~28 GB is possible, below that macOS starts to swap |
| `contextLength` | 65536 | opencode's window. Pinned, so a changed GPU limit does not switch Ollama's automatic tier. MLX sizes its parallelism from it; GGUF models allocate it. Measured with qwen3.8:27b-mlx: a 55k-token prompt peaks at 23 GB wired (22 GB GPU), 27% memory free, no swap; past ~70k macOS swaps, and at ~82k the MLX runner crashed (Metal GPU watchdog). opencode compacts at ~49k |
| `keepAlive` | `"-1"` | Never unload when idle: Ollama has priority on ammi, and a reload loses the prompt cache too (12 s warm, 118 s after an eviction, see `maxLoadedModels`). The scheduler still evicts a model when another does not fit; `ollama stop <model>` frees the memory by hand. A client's own `keep_alive` (e.g. Open WebUI's) overrides this per request |
| `maxLoadedModels` | 2 | The chat model stays loaded beside embeddinggemma (Paperless), so an embedding call no longer evicts it and its prompt cache (measured: 12 s warm, 118 s after an eviction, 8.8k-token prompt). Measured resident: qwen3.8:27b-mlx at 64k 18.5 GB, embeddinggemma (2k context) 0.7 GB, together ~19.2 GB of the 26 GiB GPU limit; a full 55k prompt adds ~4 GB. Two of the large models do not fit: Ollama's scheduler unloads one when the other does not fit |
| `numParallel` | 1 | Per model. One coding session; more would multiply a GGUF model's 64k KV cache. embeddinggemma gets one 2k slot |
| `defaultModel` | `gemma4:26b-mlx` | `ollama-check --load` loads it; opencode uses it. Replaced `qwen3.8:27b-mlx`, which was too slow on the M2 Pro; the measurements above are still qwen3.8's |
| `kvCacheType` | `q8_0` | Halves the KV cache of GGUF models (llama.cpp runner, flash attention is on automatically on Metal). MLX models ignore it |
| `memoryWatch.maxFootprintMb` | 24576 (default) | The chat model's runner grows with use; above this it is reloaded when idle ([Memory watcher](#memory-watcher)) |

Not set on purpose: `OLLAMA_FLASH_ATTENTION` (llama.cpp only, its automatic mode already enables it on Metal). Further variables (e.g. `OLLAMA_KV_CACHE_POLICY=lean|balanced|warm` for the MLX conversation cache, `OLLAMA_KV_CACHE_DISK_SIZE`) go into `my.ollama.environment`; `ollama serve --help` lists all. The effective values are in the `server config` line of the log after every start (`grep 'server config' ~/Library/Logs/ollama.log | tail -1`).

Energy: `my.headless.pmset` (default `{ powernap = 0; }`) is applied at every switch with `pmset -a`, logging each value it changes; sleep, autorestart and Wake-on-LAN keep their own options. Power draw needs root: `sudo powermetrics -n 5 -i 1000 --samplers cpu_power,gpu_power`.

### Models

```bash
ollama list                       # installed (in ~/.ollama/models)
ollama ps                         # loaded, with memory use
ollama pull gemma4:26b-mlx        # MLX builds (-mlx tags) are the fast path on Apple silicon
ollama rm <model>
ollama run gemma4:26b-mlx         # chat in the terminal over SSH
```

Pick models up to ~18 GB so they fit with their KV cache into the GPU limit.

### Test

```bash
ollama-check                                                     # on ammi: GPU limit, pf allowlist, API, models, chat model's footprint, what is loaded
ollama-check --load                                              # also loads defaultModel and checks its GPU memory against the limit
curl -s http://<ammi-ip>:11434/api/version                       # from the nuc
curl -s http://<ammi-ip>:11434/api/chat -d '{"model":"gemma4:26b-mlx","stream":false,
  "messages":[{"role":"user","content":"Say hi in five words."}]}' | jq -r .message.content
curl -m 3 http://<ammi-ip>:11434/api/version                     # from any other host: connection refused
sudo pfctl -a com.apple/ollama -sr                                # on ammi: the loaded rules
```

From a laptop, tunnel instead of opening the port: `ssh -L 11434:127.0.0.1:11434 andy@ammi.local`, then use `http://localhost:11434`.

A `launchctl kickstart` returns before the job has run, so `ollama-check` first retries for about a minute until the pf loader has finished, then about a minute until the API answers.

### Memory watcher

The MLX runner of the chat model grows with use: 17 GB fresh, 19 to 21 GB after one to three long conversations, 30.5 GB after a night, 43.7 GB at the most, and then macOS kills processes. `org.nixos.ollama-memory-watch` (`my.ollama.memoryWatch`, runs as `andy`) therefore checks `defaultModel` every `intervalSeconds` (300):

- It measures the physical footprint of the runner process with `/usr/bin/footprint`; `ps` and RSS leave out the GPU memory. At or below `maxFootprintMb` (24576) it does nothing.
- Above the limit it reloads the model, but only while no request runs: no client connection together with a server-to-runner connection, and no CPU time used by the runner, over 5 seconds. Otherwise the next pass tries again. Ollama keeps its connection to the runner open for up to 90 seconds after a request, so a reload waits at least that long when the client also stays connected.
- A reload unloads the model through the API and loads it again with the server's `keepAlive`. The conversation cache in memory is lost, so the next prompt is slow once. It restarts no server and kills no process, and embeddinggemma stays loaded. A request that comes in meanwhile waits for the load.
- If the watcher's own load fails, the next pass tries again. If the runner has died, the next pass loads the model as long as the server still lists it (`ollama ps`). A model that was stopped by hand (`ollama stop`), evicted for another one or not used since Ollama started stays unloaded until the next request.

It works for MLX models only; a GGUF model runs in a different process.

Log: `~/Library/Logs/ollama-memory-watch.log`, rotated like `ollama.log` ([Logs](#logs)). Passes without a reload write nothing:

```
2026-12-22 03:10:07 gemma4:26b-mlx reloaded: footprint 30512 MiB -> 17021 MiB (limit 24576 MiB)
2026-12-23 04:15:09 loading gemma4:26b-mlx failed; trying again on the next pass
```

The first line is a reload (footprint before and after). Any other line is an error; the same error is written once, not on every pass. While Ollama is stopped on purpose, one line says that the API does not answer. "is above … right after a load" means the limit is too low for the model.

```bash
ollama-check                                                      # one line: footprint against the limit
ollama-memory-watch                                               # one pass by hand; no output = nothing to do
sudo launchctl kickstart system/org.nixos.ollama-memory-watch     # one pass through launchd
sudo launchctl bootout system/org.nixos.ollama-memory-watch       # off until the next reboot or switch
```

Off for good: `memoryWatch.enable = false` in `hosts/ammi/default.nix`, then `just switch`. A different limit: `memoryWatch.maxFootprintMb`.

### opencode

`opencode` in a project directory on ammi (over SSH) codes against the local `defaultModel` with a 64k window; it compacts at 75% of it. Permissions are the same allow/ask/deny lists as the sandbox VMs' opencode (`modules/system-manager/llm/permissions.nix`): no `git push`, `ssh` or `curl` in the shell, no edits under `.github/workflows`, no files outside the project except temp, Homebrew and system paths; push from your own shell. A repo's own `opencode.json` is merged after these rules and can lift them, so they guard your own repos, not untrusted ones. No cloud provider is enabled, no API keys are needed; sharing and auto-updates are off.

### Health check for monitoring

`GET http://<ammi-ip>:11434/api/version` answers `200 {"version":"…"}` while the server runs; scrape it from the nuc (e.g. a blackbox HTTP probe). `GET /api/ps` lists the loaded models and their memory.

### Open the API for another host

Add its IPv4 address (or a CIDR such as `192.0.2.0/24`) as a line to `/etc/ollama/allowed-clients` (`sudo tee -a`); `org.nixos.ollama-pf` picks it up within 5 minutes, `sudo launchctl kickstart system/org.nixos.ollama-pf` at once. No `just switch` needed. `host = "127.0.0.1"` in `hosts/ammi/default.nix` keeps Ollama on loopback only.

### Logs

`~/Library/Logs/ollama.log`, and `ollama-memory-watch.log` beside it for the [memory watcher](#memory-watcher). `org.nixos.ollama-log-rotate` checks both hourly: above `logRotation.maxSizeMb` (10) it copies a log to `<log>.1.gz` and truncates it in place, keeping `logRotation.keep` (5) old logs. Copy + truncate instead of newsyslog, because newsyslog would have to restart Ollama to make it reopen the file. The pf loader logs each change of the allowlist and its failures to `/var/log/ollama-pf.log`.

### Rollback

`sudo darwin-rebuild switch --rollback` returns to the previous generation (old daemons, old GPU limit; the pf anchor stays loaded until the next reboot, or `sudo pfctl -a com.apple/ollama -F all`). For one setting, change it in `default.nix` and `just switch`.
