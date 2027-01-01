{ config, ... }:

let
  email = "code@pollari.ch";
  # ~/.ssh/id_ed25519.pub of amba, on GitHub as signing key "amba13".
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

  # Signed commits (required by the main ruleset), with the SSH key. Name and
  # email still come from ~/.gitconfig, which this config does not manage.
  programs.git = {
    signing = {
      format = "ssh";
      key = "${config.home.homeDirectory}/.ssh/id_ed25519.pub";
      signByDefault = true;
    };
    settings = {
      tag.gpgSign = true;
      # Lets `git log --show-signature` verify the signature locally.
      gpg.ssh.allowedSignersFile = "${config.xdg.configHome}/git/allowed_signers";
    };
  };

  xdg.configFile."git/allowed_signers".text = ''
    ${email} namespaces="git" ${signingKey}
  '';
}
