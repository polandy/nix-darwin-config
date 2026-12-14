{ config, ... }:

let
  email = "code@pollari.ch";
  # ~/.ssh/id_ed25519.pub of ammi, also added to GitHub as auth and signing key.
  signingKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDw6S6iRjOhe/AxSRDfqQZL9hXxGXbb4o89sQxEcHsU7 andy@mac-mini-m2p";
in
{
  imports = [
    ../../modules/home-manager/generic/ssh.nix
  ];

  # Signed commits (required by the main ruleset), with the SSH key.
  programs.git = {
    signing = {
      format = "ssh";
      key = "${config.home.homeDirectory}/.ssh/id_ed25519.pub";
      signByDefault = true;
    };
    settings = {
      user = {
        name = "polandy";
        inherit email;
      };
      tag.gpgSign = true;
      # Lets `git log --show-signature` verify the signature locally.
      gpg.ssh.allowedSignersFile = "${config.xdg.configHome}/git/allowed_signers";
    };
  };

  xdg.configFile."git/allowed_signers".text = ''
    ${email} namespaces="git" ${signingKey}
  '';
}
