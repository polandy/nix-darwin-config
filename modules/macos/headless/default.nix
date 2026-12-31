# Headless Mac server: power, SSH, optional Tailscale, fewer background services. See docs/user/ammi.md.
{ config, lib, ... }:

let
  cfg = config.my.headless;
  user = config.system.primaryUser;
in
{
  options.my.headless = {
    enable = lib.mkEnableOption "headless server defaults";

    ssh.authorizedKeys = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = ''
        Public keys allowed to log in as the primary user. When set, these are
        the only way in: password login is off and ~/.ssh/authorized_keys is ignored.
      '';
    };

    tailscale.enable = lib.mkEnableOption "Tailscale as a root daemon (the GUI app needs a logged-in user)";

    screenSharing.enable = lib.mkEnableOption ''
      Apple's Screen Sharing (VNC on port 5900, works at the login window).
      Login with the macOS password'';

    pmset = lib.mkOption {
      type = lib.types.attrsOf lib.types.int;
      default = { powernap = 0; };
      description = ''
        `pmset -a` settings applied at activation; only differing values are
        changed, each change is logged. Power Nap only wakes a sleeping Mac for
        background tasks, which a never-sleeping server does not need.
      '';
    };

    privateHome = lib.mkEnableOption "mode 700 on the primary user's home directory (set at activation)";

    gpuWiredLimitMb = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.unsigned;
      default = null;
      description = ''
        Value for `sysctl iogpu.wired_limit_mb`: how much unified memory the GPU
        may wire. 0 sets the macOS default (about 2/3 of RAM up to 36 GB) at once,
        null only removes the daemon: the old value then stays until a reboot.
      '';
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      power = {
        sleep = {
          computer = "never";
          display = "never";
          harddisk = "never";
        };
        restartAfterPowerFailure = true;
        restartAfterFreeze = true;
      };
      networking.wakeOnLan.enable = true;

      services.openssh.enable = true;
      services.tailscale.enable = cfg.tailscale.enable;

      system.defaults.dock = {
        autohide = true;
        show-recents = false;
        persistent-apps = [
          "/Applications/Safari.app"
          "/System/Applications/System Settings.app"
          "/System/Applications/Utilities/Terminal.app"
          "/System/Applications/Utilities/Activity Monitor.app"
        ];
        persistent-others = [ ];
      };

      # Only background services that run without a GUI session need handling here.
      system.defaults.SoftwareUpdate.AutomaticallyInstallMacOSUpdates = false;
      system.defaults.CustomSystemPreferences = {
        # Security data (XProtect etc.) still installs; OS updates are done by hand.
        "/Library/Preferences/com.apple.SoftwareUpdate" = {
          AutomaticDownload = false;
          ConfigDataInstall = true;
          CriticalUpdateInstall = true;
        };
      };

      system.activationScripts.postActivation.text = ''
        # Diagnostics to Apple; set here because nix-darwin doesn't quote the domain path.
        /usr/bin/defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory" AutoSubmit -bool false
        /usr/bin/defaults write "/Library/Application Support/CrashReporter/DiagnosticMessagesHistory" ThirdPartyDataSubmit -bool false

        ${lib.concatStrings (lib.mapAttrsToList (key: value: ''
          if [ "$(/usr/bin/pmset -g | /usr/bin/awk -v k=${lib.escapeShellArg key} '$1 == k { print $2; exit }')" != "${toString value}" ]; then
            echo "pmset: setting ${key} to ${toString value}..." >&2
            /usr/bin/pmset -a ${lib.escapeShellArg key} ${toString value} || echo "pmset: setting ${key} failed" >&2
          fi
        '') cfg.pmset)}
        # Spotlight indexing of every volume, including the /nix store.
        if /usr/bin/mdutil -s / 2>/dev/null | grep -q 'Indexing enabled'; then
          echo "disabling Spotlight indexing..." >&2
          /usr/bin/mdutil -a -i off >/dev/null
        fi
      '';
    }

    (lib.mkIf cfg.privateHome {
      system.activationScripts.postActivation.text = ''
        home=${lib.escapeShellArg config.users.users.${user}.home}
        mode=$(/usr/bin/stat -f %Lp "$home")
        if [ "$mode" != 700 ]; then
          echo "setting $home to mode 700 (was $mode)..." >&2
          /bin/chmod 700 "$home"
        fi
      '';
    })

    (lib.mkIf (cfg.gpuWiredLimitMb != null) {
      # sysctl values are not persistent, so reapply at every boot.
      launchd.daemons.gpu-wired-limit.serviceConfig = {
        ProgramArguments = [ "/usr/sbin/sysctl" "iogpu.wired_limit_mb=${toString cfg.gpuWiredLimitMb}" ];
        RunAtLoad = true;
      };
    })

    (lib.mkIf cfg.screenSharing.enable {
      # Same approach as nix-darwin's services.openssh: no Full Disk Access needed.
      system.activationScripts.postActivation.text = ''
        if ! /bin/launchctl print system/com.apple.screensharing >/dev/null 2>&1; then
          echo "enabling Screen Sharing..." >&2
          /bin/launchctl enable system/com.apple.screensharing
          /bin/launchctl bootstrap system /System/Library/LaunchDaemons/com.apple.screensharing.plist
        fi
      '';
    })

    (lib.mkIf (cfg.ssh.authorizedKeys != [ ]) {
      users.users.${user}.openssh.authorizedKeys.keys = cfg.ssh.authorizedKeys;
      # 100-nix-darwin.conf is read before 101-authorized-keys.conf; sshd keeps the first value.
      services.openssh.extraConfig = ''
        PasswordAuthentication no
        KbdInteractiveAuthentication no
        PermitRootLogin no
        AllowUsers ${user}
        AuthorizedKeysFile none
      '';
    })
  ]);
}
