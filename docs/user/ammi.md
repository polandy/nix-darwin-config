# ammi: headless Mac mini

Mac mini M2 Pro, 32 GB, reached over SSH on the LAN (from outside through WireGuard). Runs Ollama for the nuc (Paperless, Open WebUI) over the LAN.

| Module | What it does |
|--------|--------------|
| `modules/macos/headless` | Never sleeps, restarts after power failure/freeze, Wake-on-LAN, SSH key-only login with keys from the repo, Screen Sharing, GPU memory limit, no Spotlight indexing, no automatic macOS updates or diagnostics upload. Also used by `amst` |
| `modules/macos/ollama` | Ollama from Homebrew (built with MLX/Metal) as a boot daemon: tuning knobs, a pf allowlist for the port, log rotation, `ollama-check` |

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
pmset -g | grep -E ' (sleep|autorestart|womp) '      # 0, 1, 1
sysctl iogpu.wired_limit_mb                          # 26624
nc -z 127.0.0.1 5900 && echo screen sharing ok
ollama-check                                         # Ollama, see below
```

## Operation

| Task | How |
|------|-----|
| Apply config | `just switch` |
| Upgrade Homebrew packages (Ollama) | `just upgrade`, then `sudo launchctl kickstart -k system/org.nixos.ollama` |
| Screen Sharing from iPad | Free: **RealVNC Viewer** → `ammi.local` (over WireGuard: the IP), user `andy` + macOS password. Paid: **Screens 5** (Apple's High Performance mode, virtual displays). Without a monitor, an HDMI dummy plug gives a proper resolution. Log out afterwards so GUI agents stop |
| Change GPU memory split | `my.headless.gpuWiredLimitMb` in `default.nix`, then `just switch` |
| Add an SSH client | Add its public key to `my.headless.ssh.authorizedKeys`, then `just switch` |
| Planned reboot | `sudo shutdown -r now` |

## Ollama

The API has no authentication, so `my.ollama.allowedClientsFile` limits port 11434 to the hosts in `/etc/ollama/allowed-clients` (setup step 5): a pf anchor (`com.apple/ollama`, a sub-anchor the stock `/etc/pf.conf` evaluates, rebuilt from the file every 5 minutes by `org.nixos.ollama-pf`) passes loopback and the listed IPv4 addresses and answers everyone else with a TCP reset. Clients must use ammi's IPv4 address; IPv6 is refused. A missing or empty file, or one not owned by root, leaves loopback only; invalid lines are skipped. Ollama starts only after the anchor has loaded (`/var/run/ollama-pf.loaded`, cleared at boot, holds the number of entries), and `ollama-check` fails if the loader has not succeeded in the last 10 minutes or allowed no client.

### Settings (`hosts/ammi/default.nix`)

| Option | ammi | Why |
|--------|------|-----|
| `my.headless.gpuWiredLimitMb` | 26624 | A ~17 GB model plus KV cache and the 4 GB MLX workspace; 6 GB stays for macOS. Up to ~28 GB is possible, below that macOS starts to swap |
| `contextLength` | 32768 | Pinned, so a changed GPU limit does not switch Ollama's automatic tier. MLX treats it as a hint (requests may ask for more via `num_ctx`); GGUF models allocate it |
| `keepAlive` | `1h` | Loading a 17 GB model takes a while; ammi does nothing else |
| `maxLoadedModels` | 1 | Two of the large models do not fit; a request for another model unloads the current one |
| `numParallel` | unset | MLX picks the parallelism from free GPU memory (1 for the 27B models) |
| `kvCacheType` | `q8_0` | Halves the KV cache of GGUF models (llama.cpp runner, flash attention is on automatically on Metal). MLX models ignore it |

Not set on purpose: `OLLAMA_FLASH_ATTENTION` (llama.cpp only, its automatic mode already enables it on Metal). Further variables (e.g. `OLLAMA_KV_CACHE_POLICY=lean|balanced|warm` for the MLX conversation cache, `OLLAMA_KV_CACHE_DISK_SIZE`) go into `my.ollama.environment`; `ollama serve --help` lists all. The effective values are in the `server config` line of the log after every start (`grep 'server config' ~/Library/Logs/ollama.log | tail -1`).

### Models

```bash
ollama list                       # installed (in ~/.ollama/models)
ollama ps                         # loaded, with memory use
ollama pull qwen3.8:27b-mlx       # MLX builds (-mlx tags) are the fast path on Apple silicon
ollama rm <model>
ollama run qwen3.8:27b-mlx        # chat in the terminal over SSH
```

Pick models up to ~18 GB so they fit with their KV cache into the GPU limit.

### Test

```bash
ollama-check                                                     # on ammi: GPU limit, pf allowlist, API, models, what is loaded
curl -s http://<ammi-ip>:11434/api/version                       # from the nuc
curl -s http://<ammi-ip>:11434/api/chat -d '{"model":"qwen3.8:27b-mlx","stream":false,
  "messages":[{"role":"user","content":"Say hi in five words."}]}' | jq -r .message.content
curl -m 3 http://<ammi-ip>:11434/api/version                     # from any other host: connection refused
sudo pfctl -a com.apple/ollama -sr                                # on ammi: the loaded rules
```

From a laptop, tunnel instead of opening the port: `ssh -L 11434:127.0.0.1:11434 andy@ammi.local`, then use `http://localhost:11434`.

### Health check for monitoring

`GET http://<ammi-ip>:11434/api/version` answers `200 {"version":"…"}` while the server runs; scrape it from the nuc (e.g. a blackbox HTTP probe). `GET /api/ps` lists the loaded models and their memory.

### Open the API for another host

Add its IPv4 address (or a CIDR such as `192.0.2.0/24`) as a line to `/etc/ollama/allowed-clients` (`sudo tee -a`); `org.nixos.ollama-pf` picks it up within 5 minutes, `sudo launchctl kickstart system/org.nixos.ollama-pf` at once. No `just switch` needed. `host = "127.0.0.1"` in `hosts/ammi/default.nix` keeps Ollama on loopback only.

### Logs

`~/Library/Logs/ollama.log`. `org.nixos.ollama-log-rotate` checks it hourly: above `logRotation.maxSizeMb` (10) it copies it to `ollama.log.1.gz` and truncates it in place, keeping `logRotation.keep` (5) old logs. Copy + truncate instead of newsyslog, because newsyslog would have to restart Ollama to make it reopen the file. The pf loader logs each change of the allowlist and its failures to `/var/log/ollama-pf.log`.

### Rollback

`sudo darwin-rebuild switch --rollback` returns to the previous generation (old daemons, old GPU limit; the pf anchor stays loaded until the next reboot, or `sudo pfctl -a com.apple/ollama -F all`). For one setting, change it in `default.nix` and `just switch`.
