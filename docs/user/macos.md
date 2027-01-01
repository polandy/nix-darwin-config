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

`vibe` (Mistral Vibe) and `opencode` come from nixpkgs (`mistral-vibe` and
`opencode` in `modules/home-manager/generic/personal-cli-tools.nix`); newer
releases arrive with `nix flake update nixpkgs`, not through their own
installers, `uv` or `npm`.

Both keep their credentials outside this repo: on the first run `vibe` asks for
a Mistral API key and stores it in `~/.vibe/.env`; `opencode auth login` stores
provider keys in `~/.local/share/opencode/auth.json`. Never commit either file.
This opencode is not the local-Ollama one on ammi (`docs/user/ammi.md`).
