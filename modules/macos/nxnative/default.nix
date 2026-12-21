# Build toolchain for nxnative (Xcode, Metal toolchain, Python venv, checkout), see docs/user/nxnative.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.nxnative;
  user = config.system.primaryUser;
  home = config.users.users.${user}.home;
  # The .app directory in the Nix store; requireFile, see docs/user/nxnative.md.
  xcodeApp = "${cfg.xcode}";
  python = pkgs.python312;
  requirements = pkgs.writeText "nxnative-requirements.txt" (lib.concatLines cfg.pythonPackages);
  # Changes when the Python or the package list changes, so the venv is rebuilt.
  venvStamp = builtins.hashString "sha256" "${python}\n${requirements}";
  asUser = "/usr/bin/sudo -u ${user} --set-home";

  buildScript = pkgs.writeShellScriptBin "nxnative-build" ''
    set -euo pipefail
    export DEVELOPER_DIR=${lib.escapeShellArg "${xcodeApp}/Contents/Developer"}
    cd ${lib.escapeShellArg cfg.checkoutDir}
    exec ${lib.escapeShellArg cfg.venvDir}/bin/python scripts/build_ipa_from_nsp.py "$@"
  '';
in
{
  options.my.nxnative = {
    enable = lib.mkEnableOption "the nxnative build toolchain (Switch games as native Mac/iOS apps)";

    xcode = lib.mkOption {
      type = lib.types.package;
      default = pkgs.darwin.xcode_27_2;
      defaultText = lib.literalExpression "pkgs.darwin.xcode_27_2";
      description = "Xcode pinned by hash; the version nxnative tests its Metal shaders with.";
    };

    checkoutDir = lib.mkOption {
      type = lib.types.str;
      default = "${home}/gaming/nxnative";
      description = "Where the repo is cloned when missing or empty; never pulled or reset afterwards.";
    };

    repoUrl = lib.mkOption {
      type = lib.types.str;
      default = "https://github.com/seedds/nxnative.git";
    };

    venvDir = lib.mkOption {
      type = lib.types.str;
      default = "${home}/.local/share/nxnative/venv";
    };

    pythonPackages = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      # From the nxnative README; backports.zstd is only needed below Python 3.14.
      default = [ "lz4" "capstone>=5,<6" "fonttools" "nsz" "zbic" "backports.zstd" ];
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ buildScript ];

    homebrew.brews = [ "xcodegen" "zstd" "glslang" ];

    # Every step only warns on failure: a missing network must not stop the switch.
    system.activationScripts.postActivation.text = ''
      # Stable path for Finder and tools that look in /Applications; points into the store.
      app=/Applications/Xcode-${cfg.xcode.version}.app
      if [ "$(/usr/bin/readlink "$app")" != ${lib.escapeShellArg xcodeApp} ]; then
        if [ ! -e "$app" ] || [ -L "$app" ]; then
          /bin/ln -sfn ${lib.escapeShellArg xcodeApp} "$app" || echo "nxnative: linking $app failed" >&2
        else
          echo "nxnative: $app exists and is not a link; leaving it" >&2
        fi
      fi
      dev=${lib.escapeShellArg "${xcodeApp}/Contents/Developer"}
      if [ "$(/usr/bin/xcode-select -p)" != "$dev" ]; then
        echo "nxnative: selecting ${xcodeApp}..." >&2
        /usr/bin/xcode-select -s "$dev" || echo "nxnative: xcode-select failed" >&2
      fi
      if ! DEVELOPER_DIR="$dev" /usr/bin/xcodebuild -checkFirstLaunchStatus >/dev/null 2>&1; then
        echo "nxnative: accepting the Xcode license, running first launch..." >&2
        DEVELOPER_DIR="$dev" /usr/bin/xcodebuild -license accept || true
        DEVELOPER_DIR="$dev" /usr/bin/xcodebuild -runFirstLaunch || echo "nxnative: xcodebuild -runFirstLaunch failed" >&2
      fi
      if ! DEVELOPER_DIR="$dev" /usr/bin/xcrun -sdk macosx metal --version >/dev/null 2>&1; then
        echo "nxnative: downloading the Metal toolchain..." >&2
        DEVELOPER_DIR="$dev" /usr/bin/xcodebuild -downloadComponent MetalToolchain \
          || echo "nxnative: Metal toolchain download failed" >&2
      fi

      checkout=${lib.escapeShellArg cfg.checkoutDir}
      if [ ! -e "$checkout/.git" ]; then
        if [ ! -d "$checkout" ] || [ -z "$(/bin/ls -A "$checkout")" ]; then
          echo "nxnative: cloning into $checkout..." >&2
          ${asUser} /bin/mkdir -p "$checkout" \
            && ${asUser} ${pkgs.git}/bin/git clone ${lib.escapeShellArg cfg.repoUrl} "$checkout" \
            || echo "nxnative: clone failed" >&2
        else
          echo "nxnative: $checkout is not empty and not a git checkout; not cloning" >&2
        fi
      fi

      venv=${lib.escapeShellArg cfg.venvDir}
      if [ "$(/bin/cat "$venv/.nix-stamp" 2>/dev/null)" != ${venvStamp} ]; then
        echo "nxnative: creating the Python venv in $venv..." >&2
        ${asUser} /bin/rm -rf "$venv" \
          && ${asUser} ${python}/bin/python3 -m venv "$venv" \
          && ${asUser} "$venv/bin/pip" install --quiet --disable-pip-version-check -r ${requirements} \
          && ${asUser} /bin/sh -c 'echo "$1" > "$2/.nix-stamp"' _ ${venvStamp} "$venv" \
          || echo "nxnative: venv setup failed; retried at the next switch" >&2
      fi
    '';
  };
}
