{ osConfig, ... }:

let
  email = "code@pollari.ch";
in
{
  imports = [
    ../../modules/home-manager/generic/ssh.nix
    ../../modules/home-manager/generic/local-coding.nix
    ../../modules/home-manager/generic/git-signing.nix
  ];

  my.localCoding = {
    inherit (osConfig.my.ollama) enable;
    baseUrl = "http://127.0.0.1:${toString osConfig.my.ollama.port}/v1";
    model = osConfig.my.ollama.defaultModel;
    contextLength = osConfig.my.ollama.contextLength;
  };

  my.gitSigning = {
    inherit email;
    publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDw6S6iRjOhe/AxSRDfqQZL9hXxGXbb4o89sQxEcHsU7 andy@mac-mini-m2p";
  };

  programs.git.settings.user = {
    name = "polandy";
    inherit email;
  };
}
