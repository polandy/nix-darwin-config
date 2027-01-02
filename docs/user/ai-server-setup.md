# AI server setup (Mac Studio, host `amst`)

Sets up `amst` as a headless Ollama server on the LAN, with the chat model [ammi](./ammi.md) served before, and with [ComfyUI](./comfyui.md) for images. Background, memory plan and what is parked: [docs/dev/ai-server.md](../dev/ai-server.md).

## 1. macOS setup assistant (screen + keyboard)

1. Create the admin user **`andy`** (the config expects `/Users/andy`). An Apple ID is not needed.
2. **FileVault off**, otherwise the Mac stops at the unlock screen after every power cut. If it is on: `sudo fdesetup disable`, then wait until `fdesetup status` says it is off.
3. Install pending macOS updates.

At the screen, go on with step 2. To run it over SSH instead, turn on System Settings → General → Sharing → **Remote Login** and install a key first. The switch ends password logins and ignores `~/.ssh/authorized_keys`: only the keys in `modules/macos/headless/authorized-keys.nix` work afterwards. From a client with such a key:

```bash
ssh-copy-id andy@<amst-ip>
ssh -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no andy@<amst-ip> hostname   # must work before you go on
```

## 2. Bootstrap

On the Mac:

```bash
curl -fsSLO https://raw.githubusercontent.com/polandy/nix-darwin-config/main/hosts/amst/bootstrap.sh
less bootstrap.sh     # read before running
bash bootstrap.sh
```

It asks for two things, both at the start:

- the **IPv4 address (or CIDR) of the client** that may use Ollama and ComfyUI and read the host metrics. It is written to `/etc/ollama/allowed-clients` and `/etc/node-exporter/allowed-clients`, only on this Mac. `CLIENT_ADDRESS=<ip> bash bootstrap.sh` answers it in advance;
- your **password**, once, for sudo.

Then it installs Homebrew and Nix, clones the repo to `~/dev/nix-darwin-config`, checks that the switch locks no one out, switches to `.#amst`, downloads the configured chat model (about 17 GB, nothing else) and ends with `ollama-check --load`.

The script can be run again at any time: finished steps are skipped. An existing clone is not updated; run `git pull` there first if you need a newer version. `REPO_DIR=…` and `REF=…` choose another directory or branch for the clone.

| It stops with | Do this |
|---------------|---------|
| `the switch would lock out these keys` | Add the keys to `modules/macos/headless/authorized-keys.nix`, or remove them from the Mac |
| `you are logged in with a password` | Install a key as in step 1 and log in with it |
| `Unexpected files in /etc` | Rename them as the message says (`*.before-nix-darwin`) |
| `Keep this session open` | The SSH keys did not arrive. Do not log out; look at the switch's output above |
| `Ollama does not answer` | `tail ~/Library/Logs/ollama.log`, `cat /var/log/ollama-pf.log` |

## 3. Check, then go headless

From the client, before you log out on the Mac:

```bash
ssh andy@<amst-ip> ollama-check                    # a new login with the key
curl -s http://<amst-ip>:11434/api/version         # Ollama
curl -s http://<amst-ip>:9100/metrics | head -3    # host metrics
```

From any other host these ports and 8188 must refuse the connection. Then unplug the screen and keyboard.

ComfyUI still needs its models: [first start](./comfyui.md#first-start).

## 4. Move the clients

In each client, replace ammi's address with `http://<amst-ip>:11434`; the model name stays the same. A client that also uses embeddings needs that model first: `ollama pull embeddinggemma` on `amst`. To go back, turn ammi's Ollama on again ([how](./ammi.md#back-to-workers)) and enter the old address.

## Operation

As on ammi: [Ollama](./ammi.md#ollama) (settings, logs, memory watcher, more clients), [host metrics](./ammi.md#host-metrics), [AI server metrics](./ammi.md#ai-server-metrics) and [herdr-core](./ammi.md#herdr-core), with the settings in `hosts/amst/default.nix`.

| Task | How |
|------|-----|
| Apply config | `cd ~/dev/nix-darwin-config && git pull && just switch` |
| Upgrade Homebrew packages | `just upgrade`, then `sudo launchctl kickstart -k system/org.nixos.ollama` |
| Change the chat model | `defaultModel` in `hosts/amst/default.nix`, `just switch`, `ollama pull <model>` |
| Status | `ollama-check`, with `--load` also loads the chat model |
| Planned reboot | `sudo shutdown -r now` |
