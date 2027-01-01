# macOS Setup Notes

## Manual Font Installation (Required)

Due to licensing restrictions, Apple's proprietary fonts cannot be automatically installed via Nix. You **must** manually download and install them for the Sketchybar UI to render correctly:

1. **SF Pro Fonts:** [Download from Apple Developer](https://developer.apple.com/fonts/) (Install the `SF Pro` family).
2. **SF Symbols:** [Download SF Symbols 6](https://developer.apple.com/sf-symbols/) (Required for system icons like CPU, RAM, and Battery).

*Note: The `sketchybar-app-font` is handled automatically via Homebrew Cask once the requirements above are met.*

## GUI App Permissions (TCC)

**Rule: any app that needs macOS system permissions (Accessibility, Full Disk Access,
Screen Recording, Input Monitoring, App Management, …) must be installed via
[Homebrew Cask](https://github.com/Homebrew/homebrew-cask) — never as a Nix package.**

macOS grants these permissions by binary path or bundle ID. Nix packages install to
`/nix/store/<hash>-<name>/`, and the hash changes with every update — macOS then silently
revokes the permission after each `darwin-rebuild switch`. Homebrew Cask installs to
`/Applications/<App>.app` with a stable path and bundle ID, so permissions persist.

The failure mode is easy to misdiagnose: the app keeps running but its permission-dependent
features stop working without any error.

Currently covered: AeroSpace (Accessibility). When adding a new app,
check whether it will request a TCC permission — if yes, it goes in the homebrew casks list.

## Colima Container Runtime

[Colima](https://github.com/abiosoft/colima) provides a seamless way to run Docker workloads in a virtualized environment using Apple's Virtualization framework.

On `ammi` it is declared ([ammi.md](./ammi.md#docker)), currently off; do not start it by hand there. On the other Macs, start an instance with settings for Apple Silicon:

* `colima start --vm-type=vz --vz-rosetta --cpu 2 --memory 2 --disk 20`
  (`vz` and Rosetta run x86 images natively on Apple Silicon instead of through QEMU)

## Coding CLIs on amba: Mistral Vibe and opencode

`vibe` (Mistral Vibe) and `opencode` are set up in `hosts/amba/home.nix`, on
amba only: `pkgs.mistral-vibe` as a plain package and `programs.opencode`. Vibe
does not use home-manager's `programs.mistral-vibe`, because that module always
links a read-only `~/.vibe/config.toml` from the store, which vibe's own setup
wants to write. Newer releases arrive with `nix flake update nixpkgs`, not
through their own installers, `uv` or `npm`.

Both keep their credentials outside this repo: on the first run `vibe` asks for
a Mistral API key and stores it in `~/.vibe/.env`; `opencode auth login` stores
provider keys in `~/.local/share/opencode/auth.json`. Never commit either file.
This opencode is not the local-Ollama one on ammi (`docs/user/ammi.md`).

## Signed commits on amba

The `main` ruleset accepts only signed commits. `hosts/amba/home.nix` turns on
SSH signing with `~/.ssh/id_ed25519` for every commit and tag, and writes
`~/.config/git/allowed_signers` so `git log --show-signature` can check them.
The public half of that key must be on GitHub as a **signing** key (it is, as
`amba13`): `gh auth refresh -h github.com -s admin:ssh_signing_key`, then
`gh ssh-key add ~/.ssh/id_ed25519.pub --type signing --title <name>`. Only the
public key is in this repo; the private key never leaves the Mac. Name and email
still come from the unmanaged `~/.gitconfig`.
