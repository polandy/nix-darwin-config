{ ... }:

{
  imports = [
    ../../modules/home-manager/macos/syncthing.nix
    ../../modules/home-manager/generic/ssh.nix
    ../../modules/home-manager/generic/personal-cli-tools.nix
    ../../modules/home-manager/generic/git-signing.nix
    ../../modules/home-manager/generic/llm-agents.nix
    ../../modules/home-manager/macos/aerospace-desktop
    ../../modules/home-manager/macos/ghostty.nix
  ];

  my.gitSigning = {
    email = "code@pollari.ch";
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDhqK4BM94boG+iHWdWmv1nC/GedYGTHg33/Yc+j1nIA andy@MacBook-Air-13.local";
  };
}
