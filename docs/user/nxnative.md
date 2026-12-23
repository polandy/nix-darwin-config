# nxnative

`modules/macos/nxnative` (`my.nxnative.enable`, on `ammi`) sets up the build toolchain for [nxnative](https://github.com/seedds/nxnative), which packs your own Switch games into native Mac apps or IPAs. Game files and `prod.keys` stay outside this repo.

## What the switch does

| Step | How |
|------|-----|
| `nxnative-build` | Nix package |
| `xcodegen`, `zstd`, `glslang` | Homebrew |
| Xcode 27.2 | `pkgs.darwin.xcode_27_2` (`my.nxnative.xcode`, pinned by hash, the version nxnative tests with) in the Nix store, linked as `/Applications/Xcode-27.2.app`, selected with `xcode-select`, license accepted, first launch run, Metal toolchain downloaded |
| Repo | cloned into `~/gaming/nxnative` if that folder is missing or empty; never pulled afterwards |
| Python | venv in `~/.local/share/nxnative/venv` with nixpkgs Python 3.12 and `my.nxnative.pythonPackages`; rebuilt when either changes |

The Xcode setup, repo and venv steps only warn when they fail, so a missing network does not stop the switch. Without Xcode in the Nix store the switch stops at the build (below).

## Once by hand: Xcode into the Nix store

Apple only hands out Xcode after an Apple ID login, so Nix cannot download it (`requireFile`). Until it is in the store, `just switch` stops with a message naming the file. Once, on ammi:

1. Download `Xcode_27.2.xip` from <https://developer.apple.com/download/all/?q=Xcode%2027.2> (any machine, then copy it over).
2. Unpack it and add it to the store; the hash must match the one in nixpkgs:

   ```bash
   cd ~/Downloads
   xip --expand Xcode_27.2.xip                           # unpacks Xcode.app next to it, works over SSH
   nix-store --add-fixed --recursive sha256 Xcode.app    # takes a while
   rm -rf Xcode.app Xcode_27.2.xip
   ```

3. Switch and check:

   ```bash
   just switch
   xcodebuild -version                  # Xcode 27.2
   xcrun -sdk macosx metal --version    # 32023.922
   ```

The store copy is part of the system closure, so `just clean` keeps it. No App Store, `mas` or `xcodes`: `mas` finds apps through Spotlight, which `my.headless` turns off. A hand-installed `/Applications/Xcode.app` is no longer used and can be deleted. No extra platforms are needed for Mac apps; for IPAs, `xcodebuild -downloadPlatform iOS`.

## Building a game

`nxnative-build` runs `scripts/build_ipa_from_nsp.py` from the checkout with the venv's Python; all arguments go to the script:

```bash
nxnative-build ~/Games/<game> -k ~/keys/prod.keys --platform mac-app   # Switch 1
nxnative-build ~/Games/<game>.nup --platform mac-app                   # Switch 2
```

Update the checkout with `git -C ~/gaming/nxnative pull`.

## Playing on ammi

Ollama wires up to 26 GB for the GPU (`gpuWiredLimitMb`). It is currently off on ammi; when it runs, stop it while playing and start it again afterwards:

```bash
sudo launchctl bootout system/org.nixos.ollama
sudo launchctl bootstrap system /Library/LaunchDaemons/org.nixos.ollama.plist
```

The game needs a GUI session: Screen Sharing (`my.headless.screenSharing`) or a display.
