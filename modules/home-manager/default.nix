{ config, pkgs, lib, sops-nix, nixpkgs-latest, ... }:

{
  home-manager.useGlobalPkgs = true;
  home-manager.useUserPackages = true;
  home-manager.backupFileExtension = "backup";
  home-manager.extraSpecialArgs = { inherit nixpkgs-latest; };

  home-manager.sharedModules = [
    sops-nix.homeManagerModules.sops
    ./generic
  ];
}
