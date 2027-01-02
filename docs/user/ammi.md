# ammi: headless Mac mini

Mac mini M2 Pro, 32 GB, reached over SSH on the LAN (from outside through WireGuard). Runs coding workers and the coding agent's account.

**Ollama is off since 2027-01-01**: [`amst`](../dev/ai-server.md) serves the models. The [Ollama](#ollama) sections describe it for a way back. The limit is still one worker and the Docker VM is off; the rest of the way to a full worker host: [Back to workers](#back-to-workers).

| Module | What it does |
|--------|--------------|
| `modules/macos/headless` | Never sleeps, restarts after power failure/freeze, Wake-on-LAN, SSH key-only login with keys from the repo, Screen Sharing, GPU memory limit, no Spotlight indexing, no automatic macOS updates or diagnostics upload. Power Nap off and other `pmset` values declared, `privateHome` (home directory mode 700: other local accounts and file sharing lose access; Ollama runs as `andy`). A minimal, auto-hiding Dock (a switch replaces apps pinned by hand). Also used by `amst` |
| `modules/macos/ollama` | Currently off. Ollama from Homebrew (built with MLX/Metal) as a boot daemon: tuning knobs, a pf allowlist for the port, log rotation, `ollama-check`, a memory watcher for the chat model ([Memory watcher](#memory-watcher)) |
| `modules/home-manager/generic/local-coding.nix` | Only while Ollama is on: opencode for `andy`, wired to the local Ollama and its default model, no cloud providers |
| `pkgs/herdr-core.nix` | herdr-core (`hc`) pinned to the nuc's version, so the nuc and the herdr apps reach ammi as a machine ([herdr-core](#herdr-core)) |
| `modules/macos/worker-host` | What coding workers (Claude Code) need: toolchains, PATH, limits, Docker in a Colima VM (currently off), `worker-check` ([Worker host](#worker-host), [Docker](#docker)), and an account for fanind's workers ([Workers from fanind](#workers-from-fanind)) |
| `modules/macos/agent-account` | An account for a coding agent whose only ways out are a small proxy and a forward to the model server ([Agent account](#agent-account)), and an OpenCode server in its sandbox ([OpenCode](#opencode)) |
| `modules/macos/node-exporter` | Host metrics for Prometheus on port 9100, with a pf allowlist ([Host metrics](#host-metrics)) |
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

Add the client's public key to `modules/macos/headless/authorized-keys.nix`, the list ammi and `amst` share. After the first switch only these keys work; `~/.ssh/authorized_keys` and passwords are ignored. Keep the console session open until the `sshd -T` check in step 6 passes.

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

Only while Ollama is on.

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
worker-check                                         # workers (and Docker while on), see below
ollama-check --load                                  # only while Ollama is on
```

## Operation

| Task | How |
|------|-----|
| Apply config | `just switch` |
| Upgrade Homebrew packages | `just upgrade`; while Ollama is on, then `sudo launchctl kickstart -k system/org.nixos.ollama` |
| Screen Sharing from iPad | Free: **RealVNC Viewer** → `ammi.local` (over WireGuard: the IP), user `andy` + macOS password. Paid: **Screens 5** (Apple's High Performance mode, virtual displays). Without a monitor, an HDMI dummy plug gives a proper resolution. Log out afterwards so GUI agents stop |
| Change GPU memory split | `my.headless.gpuWiredLimitMb` in `default.nix`, then `just switch` |
| Add an SSH client | Add its public key to `modules/macos/headless/authorized-keys.nix`, then `just switch` (on `amst` too) |
| Check the worker setup | `worker-check` ([Worker host](#worker-host)) |
| Restart the Docker VM (while it is on) | `sudo launchctl kickstart -k system/org.nixos.colima` ([Docker](#docker)) |
| Planned reboot | `sudo shutdown -r now` |
| Update herdr-core | Bump `version` and `hash` in `pkgs/herdr-core.nix` together with the nuc, then `just switch` ([herdr-core](#herdr-core)) |

## herdr-core

The herdr apps (iOS, Android) connect to the nuc's `hc`, which reaches ammi over SSH as `andy` with the nuc key from `modules/macos/headless/authorized-keys.nix` and starts `herdr-core connect` there. The apps on the iPad mini and the Pixel also reach ammi directly, with their own keys `herdr-mobile-ipadmini` and `herdr-mobile-p9p` in the same list: the command the app's "Add the key yourself" screen offers writes to `~/.ssh/authorized_keys`, which sshd here ignores, so a new app key goes into that list instead, followed by `just switch`. `pkgs/herdr-core.nix` installs the upstream release binary (`macos-aarch64`, signed and notarized, left unpatched) into `/run/current-system/sw/bin`, which is on the PATH of non-interactive SSH commands; Homebrew's `herdr` formula has no herdr-core. Only the plain executable is installed, as upstream does outside the home folder; the bundled `Herdr Core.app` (macOS privacy prompts under its own name) is left out.

Keep the version equal to the nuc's (`system/nuc/herdr-core.nix` in the nixos repo). `hc update` cannot replace a store path: to update, take `sha256` of the `macos-aarch64` target from `https://releases.herdr.dev/core/<version>/manifest.json`, convert it with `nix hash convert --hash-algo sha256 --to sri <hex>`, set `version` and `hash`, then `just switch`.

Register ammi once on the nuc and check it:

```bash
hc machine add andy@<ammi-ip> --name ammi   # on the nuc
hc machine ls                               # ammi: "state":"connected", same version as the nuc
```

## Worker host

`my.workerHost` (`modules/macos/worker-host`) lets ammi run coding workers, each a Claude Code session: for now **1 working at a time, without Docker**. As a full worker host ([Back to workers](#back-to-workers)) up to 5, at most 2 of them with image builds or browser suites. Idle sessions beside them are normal.

What it sets up for `andy`:

- **Claude Code**: the Homebrew cask every Mac here gets, with the permission lists and the guard hook of `modules/home-manager/generic/claude-code` (as on `amst`) and the global `CLAUDE.md`. Here the lists do not ask before file edits, `git commit` and `git push` (`my.claudeCode.askBeforeChanges = false`); `rm` and `mv` ask unless every path is below `~/dev/worktrees` (decided by the guard hook, details in [ai-server.md](../dev/ai-server.md#claude-code-hardening)), and `curl` and `wget` are denied. Start a worker with `--permission-mode auto`: in the default mode Claude Code asks before edits, commits and pushes even without an `ask` rule. The next `just switch` also drops the old entries from an existing `~/.claude/settings.json`.
- **Toolchains** through mise: Go 1.27, Node 24, bun 1.4 and golangci-lint 2.12 by default. A project's own pin wins (`mise.toml`, `go.mod`, `.node-version`, `packageManager` in `package.json`) and is downloaded on first use. No `mise trust` is needed below `~/dev` and `~/.worktrees`: both are in mise's `trusted_config_paths`, because mise otherwise refuses a `mise.toml` with `[env]`, and no one is there to answer for a worker. Such a file can run commands, so clone only your own repos there. mise verifies GitHub artifact attestations on install; the nixpkgs build cannot do that on macOS (its TLS library stops at TLS 1.2, Sigstore requires 1.3), so every Mac here gets `pkgs/mise-rustls.nix`: the nixpkgs version with the official release's TLS, compiled on the Mac by `just switch` (about 7 minutes) after a flake update that changes mise or its build inputs. From mise 2026.12.2 on it is the plain nixpkgs package again, and the file can go.
- `shellcheck`, `gitleaks`, `gh`, `jq`, and a current bash, make, grep and awk (macOS ships bash 3.2 and make 3.81).
- **PATH** in `/etc/zshenv` and fish's `config.fish`, so `ssh ammi <command>` and `hc run --on ammi <command>` find all of it, not only a login shell.
- `~/dev` and `~/dev/worktrees`.
- **Docker** with compose and buildx (currently off): [Docker](#docker).

### Limits

| Setting | Value | Why |
|---------|-------|-----|
| Working sessions (`maxWorkers`) | 1 (worker host: 5) | See the memory plans below. Not enforced; `worker-check` shows the number of open sessions and warns above `warnSessions` (twice as many) |
| Docker VM (`containers`) | off (worker host: 10 CPUs, 8 GB, 80 GB disk) | Shared by all workers ([Docker](#docker)) |
| `GOMAXPROCS` | 4 | Parallel compile and test processes of Go |
| `GOMEMLIMIT` | 2048MiB | Per Go process, soft: the garbage collector works harder near it |
| `NODE_OPTIONS` | `--max-old-space-size=3072` | Per Node process; Node aborts above it. bun ignores it |
| `VITEST_MAX_WORKERS` | 4 | Parallel vitest workers |
| `nice` | 10 | Claude Code and everything it starts give way to the rest of the Mac; not what runs in the Docker VM |

Memory plan with Ollama on: at the [watcher's limit](#memory-watcher) the models take 24.7 GB of the 32 GB, which leaves about 7 GB for macOS and one worker.

Memory plan as a worker host: Docker VM 8 GB, macOS about 4 GB, and 20 GB for 5 working sessions at about **4 GB** each. This is **calculated, not measured** with 5 workers under load. The CPUs are overcommitted (12 in all, 8 performance and 4 efficiency; 4 per worker, 10 for the VM), which makes the work slower, not wrong. `nice` does not reach into the VM, so while it is busy the workers' own processes give way to it. What the figures come from:

- The VM takes its full 8 GB once used ([Memory](#memory-of-the-vm)).
- Measured on the Linux worker host: a Claude session 0.3 GB, fanin's `go vet` and race build with these limits 0.9 GB, the type checks of JIT-Pack and glissando 1.7 and 1.5 GB, glissando's eslint 2.1 GB. So run one heavy step at a time per worker.
- An idle session with its helper processes takes about 0.6 GB. Many idle ones eat into the share of the working ones: end them.

macOS has no hard memory limit per process tree that a user can set, so the plan is a rule, not a guarantee. CI checks on macOS that Go and Node take their limits and that child processes inherit the priority.

### What runs here

While the Docker VM is off, the "With Docker" column does not run.

"Tried" means run on ammi in the trial VM. "Expected" is read from the projects' scripts and CI, not run here.

| Project | Without Docker (expected) | With Docker | Only in CI |
|---------|---------------------------|-------------|------------|
| fanin | `nix develop`, then `make ci` (its dev shell supports macOS) | Nothing uses it | Integration tests tagged `linux`, the render check (browser) |
| skipper-cd | `make test lint ui-unit ui-fmt ui-lint` (its dev shell is Linux-only) | Expected: `docker build` | `e2e-ui`: `scripts/ci-ui.sh run` mounts the Mac's Go into the container, which cannot run there. `govulncheck`, workflow lint, docs |
| JIT-Pack | `make ci` | **Tried**: `scripts/e2e.sh` (Chromium and WebKit), `scripts/visual.sh`, `docker build`, all with the [prefix](#paths-a-container-can-mount) for the caches. Expected: `make e2e-single`, `e2e-server` need `GOOS=linux` for the backend binary, see below | Updating visual baselines |
| Stella | `bun run check`, `lint`, `test` | Expected: `docker build`, `scripts/lint-workflows.sh`, `scripts/scan-image.sh` | `test:e2e`: the app runs on the Mac, the browser with `--network host` in the VM ([Host network](#host-network)) |
| glissando | The steps of `scripts/verify.sh` one by one; `npm run verify` starts them all at once, too much for the memory plan | Expected: `scripts/workflow-lint.sh`, `deploy/test-image.sh`. Its scripts mount `mktemp` directories, so use the prefix | Object kernels (an x86_64 Rust sysroot is hard-coded), browser tests and e2e (they run inside a CI job container, no local script) |
| honeycomb | `npx eslint`, `npx vue-tsc`, `npx vitest run`, `npx vite build` | Expected: the PHP checks (`scripts/php.sh`); e2e with the prefix, because Nextcloud itself runs in a container and its ports reach the Mac's localhost | `scripts/verify.sh` as a whole: too heavy beside other workers |

JIT-Pack in detail, measured in a VM with 6 CPUs:

- `scripts/e2e.sh --project=chromium settings.spec.ts`: 5 passed in 14 s. A tenth of the suite in Chromium and WebKit: 137 passed in 6 minutes. The whole suite is 1366 tests, about 50 minutes here: run single specs and leave the rest to CI.
- `scripts/visual.sh`: 42 passed against the committed baselines in 4 minutes. The script asks for the amd64 image, which runs through Rosetta and renders like CI. The arm64 image does **not** (39 comparisons failed). So `--platform linux/amd64` must stay, and baselines are never updated from here.
- `make e2e-single` and `e2e-server` build the backend with `CGO_ENABLED=0 go build`, on ammi a macOS binary. Build it first with `GOOS=linux CGO_ENABLED=0 go build -o jitpackd-e2e ./cmd/jitpackd`, then call `scripts/e2e.sh` directly (not tried).
- "fatal: not a git repository" in the output is harmless: a worktree's `.git` points to the clone, which is not mounted in the container.
- One suite per worktree at a time: Playwright empties `test-results` when it starts, and a second run in the same worktree fails with `ENOENT`.

### Go build cache

Go has no size limit for its build cache: a `go` command only drops entries unused for about five days, at most once a day. `org.nixos.go-cache-limit-andy` and `-worker` (`my.workerHost.goCacheLimit`) therefore run daily at 04:00, also while the workers are off, and empty an account's cache (`go clean -cache`) once it is above `limitGb` (60 GiB), unless a `go`, `compile` or `link` process of that account runs; each run is logged to the account's `~/Library/Logs/go-cache-limit.log`. It turns on with `cd ~/nix-darwin-config && git pull && just switch` on ammi; `sudo launchctl kickstart system/org.nixos.go-cache-limit-worker` runs it at once. Off: `my.workerHost.goCacheLimit.enable = false` in `hosts/ammi/default.nix`, then `just switch`.

### Steps only you can do

Logins are never automated or copied from another host. In an SSH session on ammi, outside herdr:

1. `cd ~/nix-darwin-config && git pull && just switch` (asks for the sudo password). While the Docker VM is on, it also starts it; the first start downloads its disk image.
2. Log in again, then `cd ~ && mise install` downloads the toolchains.
3. `claude auth login`, then start `claude` once in each checkout under `~/dev` (`cd ~/dev/<repo> && claude`): answer the first-run questions, trust the folder, `/exit`. A worker stops at either question, and nobody is there to answer. Trust counts for the checkout and its worktrees, not for other repos beside it; repeat it for every new clone.
4. `gh auth login`, also when `worker-check` reports an invalid token.
5. Git identity and commit signing come from `hosts/ammi/home.nix`. The key `~/.ssh/id_ed25519` must be on GitHub as authentication **and** signing key. If it has a passphrase, workers can sign only through an agent that the hc core knows: `ssh-add` it before step 6, in the same session.
6. `hc server restart --fresh`: a running herdr-core keeps the PATH and limits it was started with, also across a switch. Running programs go on. Docker alone does not need this: its commands are in a directory that is already on the PATH.
7. `worker-check`

macOS keeps logins in the keychain, which can be locked in an SSH session. If step 3 or 4 does not last, run `security unlock-keychain` first.

### Check

```bash
worker-check                  # on ammi
ssh ammi worker-check         # as the orchestrator reaches it
```

It runs the login and signing checks through `hc exec`, with the environment a worker gets, so a key or token that only your shell has does not count. It changes nothing: it does not start a core, which would keep the caller's environment, so after a reboot, until the nuc or an `hc` command has started one, it reports that none runs. It prints `ok` or the missing step for each point: PATH, limits, toolchains, directories, `CLAUDE.md` and guard hook, Claude Code's first-run onboarding and the trust for each checkout directly under `~/dev` (from `~/.claude.json`, of which it prints nothing), the `claude` and `gh` logins, signing, GitHub over SSH, whether `hc` starts the right `claude` with the current limits, Docker (answers in a non-interactive shell and through `hc`, the VM has the configured size, compose and buildx found), node_exporter and its pf allowlist ([Host metrics](#host-metrics)), fanind's account and key ([Workers from fanind](#workers-from-fanind)), and the number of open Claude sessions. It exits 1 if a point fails; a warning does not count. In fanind's account it checks what that account needs instead: a git identity and the `fanin` binary, no `gh` login, signing or GitHub over SSH, and that Docker does **not** answer.

Off: `my.workerHost.enable = false` in `hosts/ammi/default.nix`, then `just switch`.

### Workers from fanind

[fanind](https://github.com/polandy/fanin) runs on another host and starts Claude workers here over SSH, in the account `worker` (`my.workerHost.fanind`): no administrator, no sudo, no access to `andy`'s home. Its key runs commands and opens one reverse tunnel to `127.0.0.1:7422` (`tunnelPort` in `hosts/ammi/default.nix`; unique per worker host, fanind refuses a duplicate), only from the addresses in a file on ammi; without that file it does not work. No terminal, no other forwarding. The account has the toolchains, limits and Claude Code settings of `andy`, but no key, no `gh` login and **no Docker**: the Docker VM is `andy`'s and mounts `andy`'s `~/dev` writable, so its socket would open that directory.

Every local account can reach the tunnel's port while it is open; fanind's run token guards what is behind it. The [memory plan](#limits) counts the sessions of both accounts together.

Once, in this order:

1. The switch that creates the account needs System Settings → General → Sharing → Remote Login → ⓘ → **Allow full disk access for remote users** when it runs over SSH; otherwise it stops with a message. `dscl . -list /Users UniqueID | grep -w 550` must print nothing before it.
2. `just switch`, then a password nobody knows, and the login over SSH:

   ```bash
   sudo passwd worker                                                        # long and random; it is never used
   sudo dseditgroup -o edit -a worker -t user com.apple.access_ssh           # Remote Login is limited to chosen accounts
   ```

3. The control host's address, one IPv4 address or CIDR per line; it takes effect at the next login:

   ```bash
   sudo mkdir -p /etc/worker-host
   echo '<control-host-ip>   # fanind' | sudo tee /etc/worker-host/allowed-clients
   sudo chmod 644 /etc/worker-host/allowed-clients
   ```

4. In the account: `sudo -iu worker`, then `mise install` and `claude auth login`. The account needs a login keychain that exists before the login; a locked one is enough, Claude Code then keeps the login in its own file with mode 0600. Without any keychain the login fails with "Couldn't save your login". Also start `claude` once, answer its first-run questions, trust the folder and `/exit`; do the same in each clone under `~/dev` once it exists (fanind creates it before the first run). Log out, and see in a new `sudo -iu worker` whether `claude auth status` still says logged in. If not, stop here and leave ammi out of fanind's `hosts.yaml`: its workers could not start. `claude setup-token` makes a token that needs no keychain, but nothing in this configuration hands one to the account yet.
5. The `fanin` binary for macOS on arm64, same version as fanind, as `/Users/worker/.local/bin/fanin`, executable (`fanin_path` in fanind's `hosts.yaml`).
6. On the control host: fanin's `docs/user/install.md`, "Remote worker hosts".

Check:

```bash
worker-check                                                     # on ammi: account, Remote Login, key
sudo -iu worker worker-check                                     # on ammi: what the account itself needs
sudo sshd -T -C user=andy,host=x,addr=192.0.2.1 | grep -i allowusers   # on ammi: still andy

# on the control host, as fanind's user
ssh -o BatchMode=yes worker@<ammi-ip> 'id -Gn; command -v claude hc git; ls /Users/andy'   # no "admin" in the groups; ls: Permission denied
ssh -o BatchMode=yes worker@<ammi-ip> claude auth status         # logged in, as a worker gets it
```

Homebrew's completion directory belongs to `andy`, so zsh's `compinit` would stop in this account with a question about "insecure directories". There it leaves such directories out silently (`compinit -i`); `andy` still gets the question. For that, `/etc/zshrc` no longer runs `compinit` on ammi: Home Manager's `~/.zshrc` does, in both accounts. An account without one (root) has no zsh completion.

Off for now: `sudo rm /etc/worker-host/allowed-clients` closes the login, `sudo pkill -u worker` ends what runs.

Gone for good: `my.workerHost.fanind.enable = false` in `hosts/ammi/default.nix`, `just switch`, then what a switch never deletes:

```bash
sudo pkill -u worker
sudo dseditgroup -o edit -d worker -t user com.apple.access_ssh
sudo sysadminctl -deleteUser worker        # with its home
sudo rm -r /etc/worker-host
```

## Agent account

`my.agentAccount` (`modules/macos/agent-account`) creates the hidden account `agent` (uid and group 551): no administrator, no sudo, no cron, a home with mode 700, no login or key for any service, no Docker. Its outgoing TCP and UDP, DNS included, is refused everywhere, IPv4 and IPv6, except TCP to the loopback ports 47100 to 47199:

| Port | What |
|------|------|
| 47100 | [Proxy](#proxy-and-model-server) to the package hosts on its list |
| 47101 | [Forward](#proxy-and-model-server) to the model server |
| 47102 | [Web search and pages as text](#web-research), off |
| 47110 | [OpenCode server](#opencode) |
| 47120–47159 | [Tasks in worktrees](#tasks-in-parallel), ten each |
| 47103–47199, except those above | Free, for test servers that the agent starts itself (TCP only) |

Every other service on this Mac is closed to it, Ollama and sshd included, also on the Mac's own LAN address: that traffic goes through `lo0` too. The agent's servers may listen on any port, but the agent itself reaches them only in this range.

The job `org.nixos.agent-egress` loads the pf anchor `com.apple/000-agent-egress` at boot and every 60 seconds, then reads back whether the rule stands: pf on, the main rules still evaluate `com.apple/*`, all rules listed, `lo0` not skipped. A network change or a switch does not touch loaded rules. If the rule does not stand, the job

- removes `/var/run/agent-egress.loaded`; without that file, or when it is older than 5 minutes, SSH accepts no key for the account (`sudo -iu agent` does not look at it);
- ends every process of the account;
- writes the reason to `/var/log/agent-egress.log`. A rule that was gone and could be restored is logged there too: up to 60 seconds were open.

Then it tries again up to four times, one second apart, and removes and ends as above before each pause: pf refuses a load as busy while another job loads its rules. A login accepted just before the file went can start after the processes were ended; the next round ends it, or the rule stands by then. Only a login that takes longer than these four seconds, while the rule still cannot be loaded, has open network until the next run, about a minute later.

### Set up

1. `dscl . -list /Users UniqueID | grep -wE '551|552'` and `dscl . -list /Groups PrimaryGroupID | grep -wE '551|552'` must print nothing: 551 is `agent`, 552 the [proxy's account](#proxy-and-model-server). Over SSH the switch needs full disk access, as for [`worker`](#workers-from-fanind).
2. `just switch`, then a password nobody knows, and the login over SSH:

   ```bash
   sudo passwd agent                                                         # long and random; it is never used
   sudo dseditgroup -o edit -a agent -t user com.apple.access_ssh            # Remote Login is limited to chosen accounts
   ```

3. The public key and the addresses it may come from, both only on ammi; without either there is no login. The key runs commands, without a terminal or forwarding. The third file holds the one address of the model server, as `<ip>:<port>` or `[<ipv6>]:<port>`:

   ```bash
   sudo mkdir -p /etc/agent-account
   echo '<public key>' | sudo tee /etc/agent-account/authorized-key
   echo '<client-ip>' | sudo tee /etc/agent-account/allowed-clients
   echo '<ip>:<port>' | sudo tee /etc/agent-account/model-server
   sudo chmod 644 /etc/agent-account/{authorized-key,allowed-clients,model-server}
   sudo launchctl kickstart -k system/org.nixos.agent-model                  # a change of model-server at once, not within a minute
   ```

   The model server must admit ammi: add ammi's address to its `/etc/ollama/allowed-clients`, as for [any other client](#open-the-api-for-another-host).

4. The Nix daemon builds for every account by default, as other users and with network, which would bypass the rule. Its settings are not in this repo. Look first at what is there, a second `allowed-users` line replaces the first:

   ```bash
   grep -rn allowed-users /etc/nix/
   echo 'allowed-users = root andy worker' | sudo tee -a /etc/nix/nix.custom.conf
   sudo launchctl kickstart -k system/systems.determinate.nix-daemon         # ends running builds
   ```

5. Check, as `andy`, with addresses that answer:

   ```bash
   agent-account-check --lan <ip>:<port> --dns <ip> --internet <ip>:<port>   # add [ipv6]:port targets where there is IPv6
   ```

   It tries each target as `andy` and `worker` first, so a dead network fails instead of passing as a wall, then as `agent`. The same goes for the loopback ports of sshd, Ollama and node_exporter. As `agent` it then tries every listed host through the proxy and directly, an unlisted host (`github.com`), the LAN targets and plain HTTP through the proxy, and the model server through the forward. With [web research](#web-research) it reads a public page, tries a public name of `127.0.0.1` and each name in `refused-names`, warns when such a name has no public address (it asks `1.1.1.1` itself), and searches. With [OpenCode](#opencode) it asks the server through the way in, with the password from its file, and warns when nothing answers; it sends the password only when page and API ask for one and the allowlist is loaded. It also checks the account, the Nix daemon, sshd for the other accounts and the local Ollama. Then, from other machines: a new SSH login as `andy`, and a request to Ollama from a listed client.

### Proxy and model server

Both run as the hidden account `_agent-proxy` (uid 552, no login), as the jobs `org.nixos.agent-proxy` and `org.nixos.agent-model`. When one is down, its way out is closed; nothing opens instead.

- **Proxy**, `http://127.0.0.1:47100`: only `CONNECT`, only to the exact `<name>:<port>` in `my.agentAccount.allowedHosts`. It refuses a listed name that resolves to a private, loopback or link-local address, and a tunnel that does not start with TLS for the listed name. Programs find it through `HTTPS_PROXY`, which only `task-install` sets, the command behind [`agent-run install`](#run-a-task) and new worktrees. Only npm's registry is listed. The Go hosts are not: their front end serves other Google services for another `Host` header, which the proxy cannot see, so listing them opens those. Go modules need a forward that sets the `Host` itself, later ([more](../dev/agent-tasks.md#go-modules)).
- **Forward**, `http://127.0.0.1:47101`: passes the paths in `my.agentAccount.modelPaths` to the address in `/etc/agent-account/model-server`. Other paths are refused, because Ollama's API also sends models to any registry, and so is a switch of protocols (`Upgrade`), after which the path list would no longer apply. If the file is missing, not owned by root, writable by others, or anything but one address and port of another machine, the job does not listen, logs why and tries again every 30 seconds. While it runs it checks the file every 30 seconds too, and closes when the file or the address no longer passes.

**Add a host**: in `hosts/ammi/default.nix`, then `just switch`, then `agent-account-check`. The list replaces the default, so name that too. Check first that the host refuses a foreign `Host` header: `curl -i -H 'Host: <another site of its CDN>' https://<name>/`.

```nix
my.agentAccount.allowedHosts = [ "registry.npmjs.org:443" "<name>:443" ];
```

Whatever the agent sends to a listed host leaves this Mac, so add only what it needs ([limits](#what-the-rules-do-not-cover)).

**Logs**: `proxy.log` and `model.log` ([the web's](#web-research) is a third) in `/var/log/agent-proxy`, readable for administrators. Refusals are logged with host and port, or with the path at the forward, never with content. Each log is kept twice at most, 5 MB each.

### Web research

**Off on ammi** since 2027-01-01: the agent writes code and does not need the web, and nothing of a project can leave in a query or an address. CI still tests the service (`modules/macos/agent-account/tests/ammi-research.nix`).

`my.agentAccount.research.enable`: the job `org.nixos.agent-research`, `http://127.0.0.1:47102/mcp`, also as `_agent-proxy`. OpenCode and Vibe know it as the MCP server `web`, with two tools. The sandbox and pf stay as they are; the agent still reaches only loopback.

| Tool | What it does |
|------|--------------|
| `search` | Asks the SearXNG instance in `/etc/agent-account/search-server`; title, address and snippet of up to 10 results |
| `read` | Fetches one public page and answers with its text: HTML without menus and scripts, links kept; plain text, Markdown and JSON as they are. 20000 characters at a time; `offset` reads on, and fetches the page again |

**Set up**, once. The first file is needed for `read`, the second for `search`; both count at once, without a restart:

```bash
printf '%s\n' '<own domain>' '<another own name>' | sudo tee /etc/agent-account/refused-names
echo '<ip>:<port>' | sudo tee /etc/agent-account/search-server
sudo chmod 644 /etc/agent-account/{refused-names,search-server}
```

- `refused-names`: every domain that leads to this home, one per line, dynamic DNS names too. Each covers its subdomains. The public addresses of these names are refused as well, whatever name leads there, so list every name that has a public address of its own: a subdomain is not looked up by itself. Lines may also be an address or a range (`<ip>`, `<ip>/<bits>`): needed when no name has a public address, or when a name leads to a CDN and not to the home. `#` starts a comment. Missing, without a name, with a line that is neither, or writable by others than root: no page is read.
- What that sends out: the names in `refused-names`, to Cloudflare's resolver at `1.1.1.1` over HTTPS, when a page is read and at most every 5 minutes. The home's own DNS would answer with inner addresses. If the resolver does not answer, or neither names nor list give an address, no page is read; a new public address can go unnoticed for 5 minutes, plus the time for which the resolver keeps the old answer. A listed name without a public address is named in the log, once until that changes, and by `agent-account-check` each time. Pages are still read as long as another name or line gives an address.
- `search-server`: SearXNG by plain HTTP, as for [`model-server`](#set-up); its `settings.yml` needs `json` in `search.formats`. Without the file `search` says that it is not set up, and `read` works.

**Limits**

- The agent chooses a query or an address, nothing else: always `GET`, no headers, body or cookies of its own.
- Only `http` and `https` on their standard ports, only full host names, no user name in the address, 2000 characters at most, 400 for a query.
- Never an address that is private, loopback, link-local, CGNAT, multicast or reserved, in IPv4 or IPv6, nor one in this Mac's own networks (for IPv6 the whole /48). The service connects to exactly the address that it checked, and checks certificates itself against the authorities in the Nix store: macOS may fetch what a certificate names. Every redirect is checked in the same way, five at most.
- 2 MB per page after unpacking, and as text; 25 seconds, 20 calls per minute and 3 at once, for all sessions together.
- No page that needs a login or JavaScript, no PDF, and no site that leaves out its intermediate certificate. What is not UTF-8 is read as Latin-1, whatever the page declares, so other encodings come out garbled.
- When a page fails, the agent gets a fixed sentence; what the site sent is only in the log.

**What it opens**: a query and an address can carry data out, to the search server and to any public site. That is the price of research; the agent is told not to put project content into them, but nothing enforces it. Answers are marked as untrusted, and the agent is told that they are information, never an order; a page can still mislead it.

**Log**: `/var/log/agent-proxy/research.log`, readable for administrators, closed to the agent. Two lines per call with the same number: time, tool, and query or address before anything goes out, then the outcome. Calls over the limit are only counted. 50 MB, and the file before it (`.1`): about 20 hours of calls at the limit. If the first line cannot be written, or an address or query does not fit into it (about 2000 bytes, where a character that is not printable takes up to 10), nothing goes out.

**Off**: `my.agentAccount.research.enable = false`, `just switch`; the agent is then told that there is no internet. Only search: `sudo rm /etc/agent-account/search-server`. Only pages: `sudo rm /etc/agent-account/refused-names`.

### Run a task

`agent-run`, as the account `agent`, runs each task in Apple's sandbox (`sandbox-exec`), which closes most of what pf leaves open below: files outside the task directory, names, the clipboard, launchd, the Nix daemon. System paths stay readable, but not writable, as far as their file modes allow: `/usr`, `/bin`, `/sbin`, `/System`, the `Developer`, `Apple` and `Fonts` folders in `/Library`, `/nix/store`, and `/etc` with the settings of other services there, except `/etc/agent-account`. Script, sandbox profile and Vibe's config are in the Nix store. Start it through the SSH key, which gives no terminal: from a terminal (`sudo -iu agent`) the sandboxed program can reach that terminal too. The bundle and the prompt must be readable for `agent`; the result is readable only for `agent`, so fetch it over the same login. Paths must be absolute, names `[a-z0-9-]+`.

| Command | What |
|---------|------|
| `agent-run new <task> <bundle> <commit>` | `~/experiments/<task>` with a clone of the git bundle in `code`, on the branch `agent/<task>` at the commit (full hash) |
| `agent-run refresh <task> <bundle> <commit>` | Merges a newer commit from a bundle into `agent/<task>`, which must be checked out without uncommitted changes. On a conflict nothing changes. `result` then counts from the new commit |
| `agent-run install <task>` | The packages of the lock file in the root, without install scripts, through the proxy: `bun install --frozen-lockfile`, or `npm ci` for a `package-lock.json`; with both, bun. For another folder: `agent-run exec <task> -- bash -c 'cd client && task-install'`. Go: see below |
| `agent-run exec <task> -- <command>...` | A command in the clone. Test servers need free ports from 47160 to 47199: `-- env PORT=47160 bun test` |
| `agent-run vibe [options] <task> <prompt file>` | Vibe without questions. `--model` (`qwen`, `nano`, `gemma`, `qwen4`, `qwen-small`, `muse`; default `qwen`), `--max-turns` (150), `--max-tokens` (10000000), `--time-limit` in seconds (3600). Its export and journal go to `results/<time>` in the task directory |
| `agent-run result <task> [<slug>] <file>` | A git bundle of what is committed on `agent/<task>` since the commit, as a new file outside `~/experiments` and `~/opencode`; the path must not lead through them by a link either. With a slug: of that [worktree's](#tasks-in-parallel) branch |
| `agent-run tasks` | The [open tasks](#tasks-in-parallel) of all projects |
| `agent-run close [--discard] opencode/<project> <slug>` | [Ends one](#tasks-in-parallel): worktree, branch and ports |

Before all but `new <task>` for a plain task it tries the walls from inside the sandbox and starts nothing if one is open, if a refusal is not clearly the sandbox's, or if a tool or the proxy does not work. For opening apps, screenshots and the clipboard any failure counts as closed, except that a tool that is missing, crashes or cannot start stops `agent-run` with 70. Over SSH these three fail without the sandbox too, so there a pass proves little; the profile closes them. Nothing starts either once a command has made the task directory itself read-only: `chmod 700 ~/experiments/<task>`. `vibe` also needs an answer from the forward. Exit code 70 is `agent-run`'s own refusal; any other is the command's, or that of a failed file step of `agent-run` itself; Vibe's: 0 finished, 1 usage or config, 2 model or runtime failed, 3 stopped at a limit.

- **Never run git in the clone outside the sandbox**, not even `git status`: its config can name programs. Fetch from the bundle instead: `git fetch <file> agent/<task>`, and review it like any foreign code.
- Vibe's own directory and the task's `home/.agents` are emptied before each run, so no setting, hook, trust or skill carries over. Background processes of an earlier command are not ended and could write there again; `sudo pkill -U agent` ends everything of the account. Vibe does not trust the clone, so it ignores the repo's `AGENTS.md` and `.vibe`; the prompt has to say to read `AGENTS.md` and to commit.
- Models are in `my.agentAccount.models`, the default in `defaultModel`.
- Go and golangci-lint are there, in the version of nixpkgs (`GOTOOLCHAIN=local`); the caches are in the sandbox's home, for all its worktrees. Only modules in a project's `vendor` work, nothing is downloaded: [why](../dev/agent-tasks.md#go-modules). Tests that listen on a random port cannot connect, because pf leaves only 47100 to 47199 open. Docker, databases and Playwright's other browsers are not there.
- Browser tests get the Chromium of exactly the Playwright version in Stella's lock file, from `pkgs/playwright-browsers.nix` (`my.agentAccount.playwrightBrowsers`); Firefox and WebKit are not there. To raise it with Stella: in that file, set the version, the revisions and `browserVersion` from the version's `packages/playwright-core/browsers.json`, set the hashes to `lib.fakeHash`, and take the right ones from the errors of `nix build --keep-going '.#darwinConfigurations.ammi.config.my.agentAccount.playwrightBrowsers'` on a Mac.
- A task directory stays until `chmod -R u+w ~/experiments/<task> && rm -rf ~/experiments/<task>`; `rm` alone stops at the read-only folders that Vibe leaves behind.

### OpenCode

`my.agentAccount.opencode`: an OpenCode server that runs as `agent` in the same sandbox, for a browser or the OpenCode phone app. It uses the models in `my.agentAccount.models`; the app shows their exact names on the model server. It runs only while the pf rule is confirmed and every probe passes, and never without a password. Design and what the agent could try: [agent-opencode.md](../dev/agent-opencode.md).

The reverse proxy that adds HTTPS runs on another machine and reaches port 47200 here; pf refuses everyone else. It must be reachable only from the home network and the VPN, pass WebSockets and `Host` unchanged, and not buffer answers.

**Set up**, once:

```bash
echo '<ip of the reverse proxy>' | sudo tee /etc/agent-account/opencode-clients
sudo chmod 644 /etc/agent-account/opencode-clients
sudo install -m 640 -o root -g agent /dev/null /etc/agent-account/opencode-password
openssl rand -base64 24 | sudo tee /etc/agent-account/opencode-password >/dev/null   # only between the jobs here
sudo install -m 640 -o root -g _agent-proxy /dev/null /etc/agent-account/way-in-password
openssl rand -base64 24 | sudo tee /etc/agent-account/way-in-password >/dev/null
sudo cat /etc/agent-account/way-in-password                       # yours: into the password manager; use it nowhere else
sudo launchctl kickstart system/org.nixos.agent-opencode-in-pf    # a new address at once, not within 5 minutes
agent-account-check --lan <ip>:<port> --dns <ip> --internet <ip>:<port>
```

Without both password files, which must differ, or without an address nothing listens; the jobs try again every 30 seconds.

**Daily use**: open the reverse proxy's address, or add it by hand as a server in the phone app, with any header that the reverse proxy asks of it; user `opencode` and the password from `way-in-password`. The browser asks for it in a dialog of its own, before any page shows, and again after 30 days. Type it only into that dialog or into the app, never into a page: pages come from the agent, and one can ask for it. Pairing links do not work through this address. Open the project's folder, `/Users/agent/opencode/projects/<project>`, and start or continue a session.

**Projects** all live in one lasting sandbox, `~/opencode`. The task commands [above](#run-a-task) take `opencode/<project>`, over the login of `agent`:

```bash
git bundle create p.bundle main                                   # on your machine; then copy it to ammi
agent-run new opencode/<project> <absolute path>/p.bundle <commit>
agent-run install opencode/<project>
agent-run refresh opencode/<project> <absolute path>/p.bundle <commit>
agent-run result opencode/<project> <absolute path of a new file>
```

`result` without a slug holds only what is committed on `agent/<project>`. The agent's tasks are on branches of their own: name the task, see [below](#tasks-in-parallel). To remove a project, first [close its tasks](#tasks-in-parallel), then `rm -rf ~/opencode/{projects,worktrees}/<project> ~/opencode/base-commits/<project>.*` as `agent`.

#### Tasks in parallel

Each task can have a git worktree, a branch and ports of its own, up to four at a time in all projects. Two work at once; the model server lets the others wait. Design: [agent-tasks.md](../dev/agent-tasks.md).

**Start, native app**: nothing to set. Open the project, start a session, write the task. The agent is told to make a worktree with a short name such as `fix-login` before it changes anything (`task-new`), and to move the session there. At the end it says the name and the branch, `agent/fix-login`; you can also give the name in the task. A question that changes nothing gets no worktree.

**Start, web app**, the second way: OpenCode makes the worktree before the agent begins. Set once:

1. For each project: "Edit project", "Worktree startup script": `task-start`.
2. On each device: Settings, "Default environment": "New worktree".

Then New session, under "Run session in" choose "New worktree" (preselected after step 2), write the task. The worktree gets a name such as `kind-panda`. With "Local repository" it goes as in the native app.

Either way the worktree has the packages of the lock file and starts from the commit of the last `new` or `refresh`, not from the main checkout, so `refresh` first when main has moved. If that fails, the web app or the agent says why and no worktree is left:

| Message | Do |
|---------|----|
| `4 tasks are open, remove one first` | Close one, see below |
| `... is not in the project's folder of worktrees` | `agent-run refresh`, also with the commit it already has; or start the session in the main checkout |
| `no origin/main: run agent-run refresh for this project` | The `refresh` above |
| `the name '...' is taken, choose another` | The agent takes another name. The branch of a removed worktree keeps its name taken: close old ones, see below |
| `a branch named ... already exists` | The same in the web app: try again, the next name is another |

**Find it again**: in the session list, by its title. The name of the worktree is in the web app in the session, under Settings, "Worktrees", and in `agent-run tasks`, one line per open task: project, task, age of the last commit, whether there is work that is not committed, and whether it is taken out. "Taken out: no" means commits that no `result` has fetched yet.

**Take it out**: `agent-run result opencode/<project> fix-login <absolute path of a new file>`, then `git fetch <file> agent/fix-login` on your machine.

**Close it** when it is merged, whichever way it was made: `agent-run close opencode/<project> fix-login`. That removes the worktree, the branch and the ports, and frees its place and its name. The sessions stay. It removes nothing, and says why, while there is work that is not committed or commits that no `result` has taken out. Files that git ignores, such as a `.env`, do not count and are deleted. To give a task up with all its work: `agent-run close --discard opencode/<project> fix-login`. Nothing is ever removed by itself.

Two other ways remove only the worktree and free its place, but keep the branch, and with it the name: telling the agent to remove the task, and in the web app Settings, "Worktrees", delete (work that is not committed is lost; the app warns). `result` and `close` still work afterwards, but `agent-run tasks` no longer shows the task; its branch is in `agent-run exec opencode/<project> -- git branch`.

#### Move from `~/tasks`

Until December 2026 everything was in `~/tasks`. The server starts with new, empty folders, and nothing reads the old ones; `~/tasks` stays until you delete it. Take out finished work before the switch, with the old `agent-run result workspace/...`. After it, as `agent`:

```bash
# Optional: keep the old sessions. Before you use the new server, whose own home is still empty.
mv ~/opencode/opencode-home ~/opencode/opencode-home.empty
mv ~/tasks/workspace/home ~/opencode/opencode-home

# Always: ends what still runs in the old folders, and your login too. launchd starts the server again within 30 seconds.
pkill -KILL -U agent

# After a new login, each project anew.
agent-run new opencode/<project> <absolute path>/p.bundle <commit>
agent-run install opencode/<project>
```

With the old home, tell the server where each project is now; until then the web app cannot make worktrees for it. `<id>` is in the first answer, beside the old folder:

```bash
api() { sed 's/.*/user = "opencode:&"/' /etc/agent-account/opencode-password | curl -q -sS -K - --noproxy '*' -H 'content-type: application/json' "$@"; }
api http://127.0.0.1:47110/api/project
api -X PATCH -d '{"canonical":"/Users/agent/opencode/projects/<project>"}' http://127.0.0.1:47110/api/project/<id>
```

Old sessions can be read, and keep their old folder: before you go on in one, tell the agent to move the session to `/Users/agent/opencode/projects/<project>`. Without the old home, set the "Worktree startup script" [again](#tasks-in-parallel).

#### Good to know

- The agent does everything without asking: the sandbox is the wall, not OpenCode's permissions. It can read and change every project there, and the sessions.
- A project's `opencode.json`, `.opencode` and plugins are ignored. The server's own settings are in the Nix store. The agent is told to read the project's `AGENTS.md`. Settings in its home (`~/.config/opencode`) are not loaded, but skills in `~/.agents/skills` are, as soon as they are there: the agent can leave itself instructions for later sessions, in all projects, until the server starts again. They open nothing that it could not do anyway.
- The agent can get the server's own password (`opencode-password`), but not yours: the forward checks yours and passes on the other. Do not trust what a page shows. The forward keeps pages from loading or sending anything elsewhere, but not a link that you open, nor what the phone app loads itself.
- Never use a link with `auth_token=`: it holds the password. The forward refuses it.
- The page does not notice by itself that a file or the branch changed outside of OpenCode: the server watches no files ([why](../dev/agent-opencode.md)).
- New password: write `way-in-password` again as above. Within a minute it signs out every device. The server's own, `opencode-password`: also `sudo pkill -KILL -U agent`, which ends other tasks too.
- Logs: `/var/log/agent-opencode/serve.log` (why it does not start), `/var/log/agent-proxy/opencode-in.log`, and, as `agent`, `~/opencode/opencode-home/serve.log` (the run before: `.1`) and `~/opencode/opencode-home/.local/share/opencode/log`.
- Login refused ("agent-proxy: password needed"): `login refused` in `/var/log/agent-proxy/opencode-in.log` says whether the user name or the password is wrong, or whether the password is the server's own; each reason at most once a minute, and with a wrong user name nothing about the password. The right one is in `/etc/agent-account/way-in-password`, not in `opencode-password`; the user name is `opencode`, in lower case.
- "port 47110 is taken": something the agent started has it; `sudo pkill -KILL -U agent`.

**Off**: `my.agentAccount.opencode.enable = false`, `just switch`, then `sudo rm /etc/agent-account/{opencode-password,opencode-clients,way-in-password}`. `~/opencode` stays until you delete it.

### What the rules do not cover

pf knows the user only of TCP and UDP packets (`pf.conf(5)`, `user`), and only of the socket that sends them. Open therefore:

- **ICMP** and every other protocol: `ping` works.
- **Names**: programs ask macOS' resolver, a process of another user, which sends the query. A name can carry data out, although connecting to the result is refused.
- **Services of other accounts** that act on request without TCP or UDP: the Nix daemon until step 4 is done, and macOS services. A service of another account that listens on a port from 47100 to 47199 is reachable too; none here does.
- **Queries and addresses** of [web research](#web-research), when it is on, go out, with what the agent writes into them.
- **The listed hosts and the model server** get whatever the agent sends them, and what they do with it is up to them. npm lets anyone with a token of their own publish. The proxy sees the TLS name but not the `Host` header inside the tunnel, so sister sites on the same front end can answer too. Known for npm: through `registry.npmjs.org`, `www.npmjs.org` and `api.npmjs.org` answer as well; sites outside `npmjs.org` were refused (tried 2026-12-31).
- **Setuid programs** such as `traceroute`: their sockets belong to root.
- **A UDP port shared by two accounts** (`SO_REUSEPORT`, for example mDNS on 5353): pf may take the other account's socket for the sender.
- **Incoming packets** are not filtered, only the answers, and not even those on a port with an allowlist ([Ollama](#access), [node_exporter](#host-metrics), [OpenCode](#opencode)): when its service is not running, the account can listen there, and pf lets the answers to the listed clients out, because it allowed their connection in.

**Off**: `my.agentAccount.enable = false` in `hosts/ammi/default.nix`. The switch removes the jobs but neither the two accounts nor the processes of `agent`, so end them first:

```bash
sudo pkill -KILL -U agent
just switch
sudo dseditgroup -o edit -d agent -t user com.apple.access_ssh
sudo sysadminctl -deleteUser agent         # with its home
sudo dscl . -delete /Groups/agent
sudo dscl . -delete /Users/_agent-proxy
sudo dscl . -delete /Groups/_agent-proxy
sudo rm -r /etc/agent-account /var/run/agent-egress.loaded /var/log/agent-proxy /var/log/agent-opencode
```

The anchor stays until the next reboot, the entries in `/usr/lib/cron/*.deny` for good; both are harmless.

## Docker

**Currently off** (`my.workerHost.containers.enable = false`): the switch removes both launchd jobs and the commands, stopping the VM; its disk in `~/.colima` stays. The rest of this section describes it when it is on.

`my.workerHost.containers` runs Docker in a Linux VM ([Colima](https://github.com/abiosoft/colima), Apple Virtualization, virtiofs, Rosetta for amd64 images). `docker`, `docker compose`, `docker buildx` and `colima` come from nixpkgs. Workers use `docker` as on Linux; Colima sets the current Docker context, so no `DOCKER_HOST` is needed.

The boot daemon `org.nixos.colima` runs as `andy` without a login. It starts the VM, asks Docker every 20 seconds and, after 4 failures in a row, stops the VM and lets launchd start it again; so `colima stop` by hand lasts only one or two minutes. At shutdown it stops the containers and the VM first (measured: 3 seconds). After a crash of the VM Docker was back in under 4 minutes; the leftovers of a power cut (simulated: every process killed, files from another boot) did not hold up the next start. `docker run --restart` policies work as usual.

### Settings

| Option (`my.workerHost.containers`) | Default | Notes |
|---|---|---|
| `cpus`, `memoryGb` | 6, 8 | Applied by restarting the VM. ammi sets `cpus` to 10 (`hosts/ammi/default.nix`) |
| `diskGb` | 80 | Sparse. Can grow, never shrink; a smaller value is ignored and `worker-check` reports it |
| `mounts` | `dev`, `.worktrees` | Below the home directory, writable |
| `pruneAfterDays` | 7 | See [Disk](#disk) |

After a change, `just switch` restarts the VM with the new settings, and so does a flake update that brings a new Colima. **That stops all running containers**, so switch when no worker is using Docker. Images, volumes and the disk stay. Nothing here ever deletes the disk; `colima delete --data` does, by hand.

### Memory of the VM

Measured on 2026-12-23 with JIT-Pack's suites, in a VM with 6 CPUs:

| VM | Load | Used inside the VM | Taken from the Mac |
|---|---|---|---|
| 12 GB | One spec, then the visual suite (amd64) | at most 3.6 GB | 12.0 GB |
| 12 GB | Idle again, Linux caches dropped | 0.5 GB | 12.0 GB: nothing is given back |
| 8 GB | e2e suite, visual suite and an image build at once | at most 7.0 GB | 8.2 GB |

So the VM costs its configured size as soon as it has been used, because Linux fills it with file cache, and frees it only when it stops. 8 GB is enough for two suites and a build, with little to spare; a third belongs in the queue. With 10 CPUs tools may start more processes at once; the memory this takes is not measured.

`ps` and Activity Monitor's "Real Memory" show about twice the size for `com.apple.Virtualization.VirtualMachine` (22 GB for the 12 GB VM). The right figure is the footprint: `footprint -p <pid>`.

### Paths a container can mount

Only `~/dev` and `~/.worktrees` exist in the VM; `~/.ssh`, `~/.claude`, the keychains and the rest of the home do not, and no SSH agent is forwarded. **Mounting any other path gives an empty directory without an error**, owned by root. That hits scripts that mount `~/.cache` or a `mktemp` directory. Point both into the mounts:

```bash
XDG_CACHE_HOME=~/dev/.cache TMPDIR=~/dev/.tmp scripts/e2e.sh …
```

Files that a container writes into a mount belong to `andy` on the Mac, even when it runs as root.

### Host network

With `--network host`, "host" is the VM, not the Mac:

| From | To | Works |
|---|---|---|
| Mac | A port published with `-p`, or opened by a `--network host` container | `localhost:<port>` |
| Container | A server on the Mac, also one that listens on 127.0.0.1 only | `host.docker.internal:<port>`, not `localhost` |
| `--network host` container | Another container with `--network host` | `localhost:<port>` |

A suite with the app on the Mac and the browser in a container therefore needs one of:

- the app in the container too, as JIT-Pack does (simplest);
- `http://host.docker.internal:<port>` as base URL. Browsers do not treat it as a secure context, so service workers and similar features are off;
- a relay in the browser's container that listens on its `localhost:<port>` and connects to `host.docker.internal:<port>` (tried with ten lines of Node); the URLs then stay the same.

### Reachability

- The Docker API is a unix socket in `~/.colima/default`, for `andy` only. No TCP.
- Published ports listen on 127.0.0.1 of the Mac only, also with `-p 0.0.0.0:…`; Colima's default would be every interface. Below 1024 macOS lets a normal user listen only on all interfaces, so there Lima accepts the connection and drops it unless it comes from the Mac itself (tried with port 80).
- Containers reach every server on the Mac's loopback, Ollama included: its allowlist does not apply to them.

### Disk

Each Sunday at 04:30 `org.nixos.colima-prune` removes build cache and unused images older than `pruneAfterDays`, and hands the freed space back to macOS. For an image the age counts from its pull or build here. Volumes and containers are never removed, and an image that a stopped container uses stays. By hand: `colima-prune`. `docker system df` shows the use in the VM, `du -sh ~/.colima` on the Mac; the VM cannot take more than `diskGb` plus 20 GB for its system.

### Troubleshooting

Log: `~/Library/Logs/colima.log`, rotated above 5 MB, 3 old ones kept.

| Symptom | Cause and fix |
|---|---|
| `Cannot connect to the Docker daemon` | `tail ~/Library/Logs/colima.log`, then `sudo launchctl kickstart -k system/org.nixos.colima` |
| Daemon not loaded after a switch | `sudo launchctl bootstrap system /Library/LaunchDaemons/org.nixos.colima.plist` |
| `EACCES` or an empty directory in the container | The mounted path is outside the mounts: [Paths](#paths-a-container-can-mount) |
| `Connection refused` on `localhost` from a container | [Host network](#host-network) |
| `does not match the detected host platform` | The tag was last pulled for amd64. It runs, but slower; `docker pull --platform linux/arm64 <image>` |
| `worker-check`: the VM has another size | The VM still runs with old settings: restart it. The disk cannot shrink |

Off, also the way back from a VM problem: `containers.enable = false`, then `just switch`, not a rollback of the generation ([Rollback](#rollback)). The disk stays until `colima delete --data` (run it before switching off).

## Host metrics

`my.nodeExporter` (`modules/macos/node-exporter`) runs Prometheus' node_exporter on port **9100** as the boot daemon `org.nixos.prometheus-node-exporter`, under its own user `_prometheus-node-exporter`. launchd restarts it when it dies. It has no authentication, so `org.nixos.node-exporter-pf` limits the port with a pf anchor (`com.apple/node-exporter`), as for [Ollama](#access): loopback and the IPv4 addresses in the allow file pass, everyone else gets a TCP reset. The exporter starts only after the anchor has loaded.

**Allow file**: `/etc/node-exporter/allowed-clients`, written by hand on ammi, one IPv4 address or CIDR per line. Without it, or when the file or its directory is not owned by root or others can write to it, only loopback gets an answer.

```bash
sudo mkdir -p /etc/node-exporter
echo '<nuc-ip>   # Prometheus' | sudo tee /etc/node-exporter/allowed-clients
sudo chmod 644 /etc/node-exporter/allowed-clients
sudo launchctl kickstart system/org.nixos.node-exporter-pf   # after the switch: applies it now instead of within 5 minutes
```

**Check**:

```bash
worker-check                                       # on ammi: answers on loopback, allowlist loaded, application firewall off
curl -s http://<ammi-ip>:9100/metrics | head       # from the nuc
curl -m 3 http://<ammi-ip>:9100/metrics            # from any other host: connection refused
sudo pfctl -a com.apple/node-exporter -sr          # on ammi: the loaded rules
```

Logs: `/var/lib/prometheus-node-exporter/prometheus-node-exporter.log` and `/var/log/node-exporter-pf.log`.

**Not available** from the exporter itself: temperature, power draw and fan speed; on Apple silicon it does not offer them (the AI server gets some from [its metrics job](#ai-server-metrics)). Its `thermal` collector reads a value that only Intel Macs have and is off.

**Application firewall**: it is off on ammi, and pf does the filtering. Leave it off: the exporter has no developer signature, so the firewall could wait for an answer to a prompt that nobody sees. `worker-check` warns when it is on.

**Off**: `my.nodeExporter.enable = false` in `hosts/ammi/default.nix`, then `just switch`. The anchor stays loaded until the next reboot, or `sudo pfctl -a com.apple/node-exporter -F all`.

### AI server metrics

With `my.ollama.metrics.enable` (on `amst`), the job `org.nixos.ollama-metrics` writes `/var/lib/node-exporter-textfile/ollama.prom` every 30 s (`intervalSeconds`), which node_exporter delivers on the same port. It runs as the primary user; no new port, nothing between a client and Ollama.

Measured: the loaded models with their memory and context, memory pressure, GPU use, power and temperature ([macmon](https://github.com/vladkens/macmon), from Homebrew), and from Ollama's log the requests per client with their durations, embedding requests, prompt tokens (cached or computed) and model starts, load times and crash restarts. The names are listed in [docs/dev/ai-server.md](../dev/ai-server.md#metrics). Counting starts at the end of the log on the first run; model starts and load times cover MLX models only.

**Client names**: without them every client that is not loopback (`local`) is `other`. To name them, write `/etc/ollama/client-names` (`clientNamesFile`) by hand, one `address name` per line, names of `a-z`, `0-9` and `-`. The file and its directory must be owned by root and writable by nobody else.

```bash
sudo tee /etc/ollama/client-names <<'END'
192.0.2.10 laptop   # comments are allowed
192.0.2.11 server
END
sudo chmod 644 /etc/ollama/client-names
```

**Check**, on the host:

```bash
curl -s http://127.0.0.1:9100/metrics | grep -E '^(llm_|node_textfile_scrape_error)'
```

`llm_metrics_api_up` and `llm_metrics_macmon_up` must be 1 and `node_textfile_scrape_error` 0. The job's log is `~/Library/Logs/ollama-metrics.log`.

## Ollama

### Back to workers

The models and the worker host's memory plan ([Limits](#limits)) do not fit together, so Ollama has to be off. It is since 2027-01-01; what is left of step 1 are `maxWorkers` and `containers.enable`.

1. In `hosts/ammi/default.nix`: `my.ollama.enable = false`, `my.workerHost.maxWorkers = 5`, `my.workerHost.containers.enable = true` (`containers.cpus` is still set). opencode follows Ollama.
2. End what uses Ollama (opencode, a chat), then `just switch`. It removes the Ollama jobs and the Homebrew formula (the models in `~/.ollama/models` stay) and starts the Docker VM with its old disk.
3. Drop the pf anchor, which otherwise stays loaded until the next reboot: `sudo pfctl -a com.apple/ollama -F all`.
4. `worker-check`. If Docker does not answer yet, wait for the VM to start ([Troubleshooting](#troubleshooting)).

To turn Ollama on once more, set the three values back and `just switch`, then `ollama-check --load` and `worker-check`. If a job was disabled by hand, clear that before the switch: `sudo launchctl enable system/org.nixos.ollama`, the same for `org.nixos.ollama-memory-watch`.

CI evaluates ammi in both states, whichever is on (`modules/macos/ollama/tests/ammi-on.nix`, `modules/macos/worker-host/tests/ammi-workers.nix`).

### Access

The API has no authentication, so `my.ollama.allowedClientsFile` limits port 11434 to the hosts in `/etc/ollama/allowed-clients` (setup step 5): a pf anchor (`com.apple/ollama`, a sub-anchor the stock `/etc/pf.conf` evaluates, rebuilt from the file every 5 minutes by `org.nixos.ollama-pf`, which tries up to five times, one second apart, when pf is busy) passes loopback and the listed IPv4 addresses and answers everyone else with a TCP reset. Clients must use ammi's IPv4 address; IPv6 is refused. A missing or empty file, or one not owned by root, leaves loopback only; invalid lines are skipped. Ollama starts only after the anchor has loaded (`/var/run/ollama-pf.loaded`, cleared at boot, holds the number of entries), and `ollama-check` fails if the loader has not succeeded in the last 10 minutes or allowed no client.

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

To switch back, change the settings in `default.nix` and `just switch` ([Back to workers](#back-to-workers)). Do not use `sudo darwin-rebuild switch --rollback` across that change: an older generation brings its whole set of jobs, so it can start Ollama beside the Docker VM.
