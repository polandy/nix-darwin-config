{ config, pkgs, ... }:

let
  email = "code@pollari.ch";
  signingKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDhqK4BM94boG+iHWdWmv1nC/GedYGTHg33/Yc+j1nIA andy@MacBook-Air-13.local";
in
{
  imports = [
    ../../modules/home-manager/macos/syncthing.nix
    ../../modules/home-manager/generic/ssh.nix
    ../../modules/home-manager/generic/personal-cli-tools.nix
    ../../modules/home-manager/macos/aerospace-desktop
    ../../modules/home-manager/macos/ghostty.nix
  ];

  home.packages = [ pkgs.mistral-vibe ];

  programs.opencode.enable = true;

  programs.git = {
    signing = {
      format = "ssh";
      key = "${config.home.homeDirectory}/.ssh/id_ed25519.pub";
      signByDefault = true;
    };
    settings = {
      tag.gpgSign = true;
      gpg.ssh.allowedSignersFile = "${config.xdg.configHome}/git/allowed_signers";
    };
  };

  xdg.configFile."git/allowed_signers".text = ''
    ${email} namespaces="git" ${signingKey}
  '';
}
