{ config, pkgs, ... }: {
  imports = [
    ../../modules/home-manager/generic
    ../../modules/home-manager/generic/ssh.nix
    ../../modules/home-manager/linux
  ];

  xdg.configFile."hypr/host.lua".source = ./hyprland.lua;

  # The Arch package ships the user unit; this is the symlink `systemctl --user enable` would create.
  xdg.configFile."systemd/user/graphical-session.target.wants/app-dev.lizardbyte.app.Sunshine.service".source =
    config.lib.file.mkOutOfStoreSymlink "/usr/lib/systemd/user/app-dev.lizardbyte.app.Sunshine.service";

  # Registered by hand as the "Desktop" app's prep-cmd in the Sunshine web UI.
  home.file.".local/bin/sunshine-prep" = {
    source = ./sunshine-prep;
    executable = true;
  };
}
