{ config, lib, ... }:

let
  cfg = config.my.gitSigning;
in
{
  options.my.gitSigning = {
    email = lib.mkOption {
      type = lib.types.str;
      description = "Email the signatures are made for, as in allowed_signers.";
    };
    publicKey = lib.mkOption {
      type = lib.types.str;
      description = "Public half of ~/.ssh/id_ed25519, as on GitHub as signing key.";
    };
  };

  config = {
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
      ${cfg.email} namespaces="git" ${cfg.publicKey}
    '';
  };
}
