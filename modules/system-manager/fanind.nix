{ config, lib, ... }:

let
  cfg = config.fanind;
  home = "/home/${cfg.user}";
in
{
  options.fanind = {
    enable = lib.mkEnableOption "the fanin daemon as a system unit (docs/user/fanind.md)";
    user = lib.mkOption {
      type = lib.types.str;
      default = "andy";
      description = "Runs fanind; must own the herdr server its Claude workers run in.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.fanind = {
      description = "fanin daemon (runs as ${cfg.user} beside the herdr server)";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      wantedBy = [ "system-manager.target" ];
      # A restart kills running tasks: the owner restarts at merge=free (docs/user/fanind.md).
      restartIfChanged = false;
      # Bare systemd environment: the tools fanind runs (git, gh, herdr, claude) come from here.
      environment.PATH = lib.mkForce "${home}/.nix-profile/bin:/usr/local/bin:/usr/bin:/bin";
      serviceConfig = {
        Type = "simple";
        User = cfg.user;
        Group = cfg.user;
        ExecStart = "${home}/.local/share/fanin/bin/fanind --config ${home}/.config/fanin";
        # Owner and forge tokens, created by hand; never read by Nix.
        EnvironmentFile = "${home}/.config/fanin/fanind.env";
        Restart = "on-failure";
        RestartSec = "5s";
        NoNewPrivileges = true;
      };
    };
  };
}
