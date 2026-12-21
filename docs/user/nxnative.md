# nxnative

`modules/macos/nxnative` (`my.nxnative.enable`, on `ammi`) sets up the build toolchain for [nxnative](https://github.com/seedds/nxnative), which packs your own Switch games into native Mac apps or IPAs. Game files and `prod.keys` stay outside this repo.

## What the switch does

| Step | How |
|------|-----|
| `nxnative-build` | Nix package |
| `xcodegen`, `zstd`, `glslang` | Homebrew |
| Xcode `/Applications/Xcode.app` (installed by hand, see below) | selected with `xcode-select`, license accepted, first launch run, Metal toolchain downloaded, all only when Xcode is installed |
| Repo | cloned into `~/gaming/nxnative` if that folder is missing or empty; never pulled afterwards |
| Python | venv in `~/.local/share/nxnative/venv` with nixpkgs Python 3.12 and `my.nxnative.pythonPackages`; rebuilt when either changes |

The Xcode, repo and venv steps only warn when they fail, so a missing Xcode or network does not stop the switch.

## Once by hand

Install Xcode from the App Store app (over Screen Sharing on ammi; 27.0 or later, nxnative tests with 27.2). Not declared with `homebrew.masApps`: `mas` finds installed apps through Spotlight, which `my.headless` turns off, so it would reinstall Xcode on every switch. No extra platforms are needed for Mac apps. Then switch:

```bash
just switch                          # selects Xcode, downloads the Metal toolchain
xcodebuild -version                  # 27.0 or later
xcrun -sdk macosx metal --version    # 32023.920 or later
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
