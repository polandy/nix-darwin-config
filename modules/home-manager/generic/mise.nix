{ lib, pkgs, ... }:

{
  programs.mise = {
    enable = true;
    package = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin (pkgs.callPackage ../../../pkgs/mise-rustls.nix { });
    enableFishIntegration = true;
    globalConfig = {
      tools = {
        go = "1.21";
        java = "17";
        maven = "3";
        node = "22";
        python = "3.12";
        usage = "latest";
      };
    };
  };
}
