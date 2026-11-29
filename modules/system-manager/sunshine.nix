{ config, lib, pkgs, ... }:

let
  # KMS capture needs CAP_SYS_ADMIN; pacman drops it on every reinstall. setcap refuses symlinks.
  setcap = pkgs.writeShellScript "sunshine-setcap" ''
    [ -e /usr/bin/sunshine ] || exit 0
    exec /usr/bin/setcap cap_sys_admin+p "$(${pkgs.coreutils}/bin/readlink -f /usr/bin/sunshine)"
  '';
in
{
  options.sunshine.enable = lib.mkEnableOption "root-side setup for the Sunshine user unit (docs/user/hyprland.md)";

  config = lib.mkIf config.sunshine.enable {
    environment.etc."pacman.d/hooks/sunshine-setcap.hook".text = ''
      [Trigger]
      Operation = Install
      Operation = Upgrade
      Type = Package
      Target = sunshine
      Target = sunshine-git

      [Action]
      Description = Granting Sunshine CAP_SYS_ADMIN for KMS capture...
      When = PostTransaction
      Exec = ${setcap}
    '';

    # Covers installs that happened before this hook existed.
    systemd.services.sunshine-setcap = {
      description = "Grant Sunshine CAP_SYS_ADMIN for KMS capture";
      wantedBy = [ "system-manager.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = setcap;
      };
    };
  };
}
