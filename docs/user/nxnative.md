# nxnative

`modules/macos/nxnative` (`my.nxnative.enable`, on `ammi`) sets up the build toolchain for [nxnative](https://github.com/seedds/nxnative), which packs your own Switch games into native Mac apps or IPAs. Game files and `prod.keys` stay outside this repo.

## What the switch does

| Step | How |
|------|-----|
| `xcodes`, `nxnative-build` | Nix packages |
| `xcodegen`, `zstd`, `glslang` | Homebrew |
| Xcode `my.nxnative.xcodeVersion` (27.2) | selected with `xcode-select`, license accepted, first launch run, Metal toolchain downloaded, all only when Xcode is installed |
| Repo | cloned into `~/gaming/nxnative` if that folder is missing or empty; never pulled afterwards |
| Python | venv in `~/.local/share/nxnative/venv` with nixpkgs Python 3.12 and `my.nxnative.pythonPackages`; rebuilt when either changes |

Each step only warns when it fails, so the switch still completes without Xcode or network.

## Once by hand

Xcode needs an Apple ID, so it is installed manually, then switched again:

```bash
xcodes install 27.2        # asks for the Apple ID; installs /Applications/Xcode-27.2.app
just switch                # selects it and downloads the Metal toolchain
xcrun -sdk macosx metal --version   # should report 32023.92x
```

For IPAs, also install the iOS platform: `xcodebuild -downloadPlatform iOS`.

## Building a game

`nxnative-build` runs `scripts/build_ipa_from_nsp.py` from the checkout with the venv's Python; all arguments go to the script:

```bash
nxnative-build ~/Games/<game> -k ~/keys/prod.keys --platform mac-app   # Switch 1
nxnative-build ~/Games/<game>.nup --platform mac-app                   # Switch 2
```

Update the checkout with `git -C ~/gaming/nxnative pull`.

## Playing on ammi

Ollama wires up to 26 GB for the GPU (`gpuWiredLimitMb`). Stop it while playing and start it again afterwards:

```bash
sudo launchctl bootout system/org.nixos.ollama
sudo launchctl bootstrap system /Library/LaunchDaemons/org.nixos.ollama.plist
```

The game needs a GUI session: Screen Sharing (`my.headless.screenSharing`) or a display.
