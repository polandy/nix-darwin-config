# ammi: headless Mac mini

Mac mini M2 Pro, 32 GB, reached over SSH on the LAN (from outside through WireGuard). Runs Ollama for other hosts (e.g. Paperless) over the LAN.

| Module | What it does |
|--------|--------------|
| `modules/macos/headless` | Never sleeps, restarts after power failure/freeze, Wake-on-LAN, SSH key-only login with keys from the repo, Screen Sharing, GPU memory limit, no Spotlight indexing, no automatic macOS updates or diagnostics upload. Also used by `amst` |
| `modules/macos/ollama` | Ollama from Homebrew (built with MLX/Metal) as a boot daemon |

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

Add the client's public key to `my.headless.ssh.authorizedKeys` in `hosts/ammi/default.nix`. After the first switch only these keys work; `~/.ssh/authorized_keys` and passwords are ignored.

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

### 5. Check

```bash
sudo sshd -T | grep -iE 'passwordauth|kbdinteractive|permitroot|allowusers'   # all "no", AllowUsers andy
ssh -o PubkeyAuthentication=no andy@ammi.local       # from a client: Permission denied (publickey)
pmset -g | grep -E ' (sleep|autorestart|womp) '      # 0, 1, 1
sysctl iogpu.wired_limit_mb                          # 24576
nc -z 127.0.0.1 5900 && echo screen sharing ok
curl -s http://ammi.local:11434/api/version          # Ollama
```

## Operation

| Task | How |
|------|-----|
| Apply config | `just switch` |
| Upgrade Homebrew packages (Ollama) | `just upgrade`, then `sudo launchctl kickstart -k system/org.nixos.ollama` |
| Ollama models | `ollama pull <model>`, `ollama list`, `ollama rm <model>` (stored in `~/.ollama/models`) |
| Ollama log | `~/Library/Logs/ollama.log` |
| Ollama API for other hosts | `http://ammi.local:11434` (no authentication: anyone on the LAN can use it) |
| Screen Sharing from iPad | Free: **RealVNC Viewer** → `ammi.local` (over WireGuard: the IP), user `andy` + macOS password. Paid: **Screens 5** (Apple's High Performance mode, virtual displays). Without a monitor, an HDMI dummy plug gives a proper resolution. Log out afterwards so GUI agents stop |
| Change GPU memory split | `my.headless.gpuWiredLimitMb` in `default.nix`, then `just switch` |
| Add an SSH client | Add its public key to `my.headless.ssh.authorizedKeys`, then `just switch` |
| Planned reboot | `sudo shutdown -r now` |
