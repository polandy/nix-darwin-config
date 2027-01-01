{
  description = "Andys nix-darwin system flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:LnL7/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    sops-nix.url = "github:Mic92/sops-nix";
    sops-nix.inputs.nixpkgs.follows = "nixpkgs";
    system-manager.url = "github:numtide/system-manager";
    system-manager.inputs.nixpkgs.follows = "nixpkgs-system-manager";
    # Held back for system-manager: since nixpkgs 2026-12-17..31, the userborn module
    # reads security.loginDefs, which system-manager does not declare yet. Drop this
    # pin (and the follows above) once system-manager evaluates with nixpkgs again.
    nixpkgs-system-manager.url = "github:NixOS/nixpkgs/1e69be93f90631933f1b6cb823bc985c152d2575";
  };

  outputs = inputs@{ self, nix-darwin, nixpkgs, home-manager, sops-nix, ... }:
    let
      myLib = import ./lib { inherit inputs; };
      inherit (myLib) mkDarwin mkHome mkSystem;
      darwinSystem = "aarch64-darwin";
      pkgsFor = system: nixpkgs.legacyPackages.${system};
    in
    {
      darwinConfigurations = {
        "ambp" = mkDarwin { host = "ambp"; };
        "amba" = mkDarwin { host = "amba"; };
        "amst" = mkDarwin { host = "amst"; };
        "ammi" = mkDarwin { host = "ammi"; };
      };

      homeConfigurations = {
        "andy@x1" = mkHome { host = "x1"; };
        "andy@coolermaster" = mkHome { host = "coolermaster"; };
      };

      systemConfigs = {
        "x1" = mkSystem { host = "x1"; };
        "coolermaster" = mkSystem { host = "coolermaster"; };
      };

      formatter = {
        ${darwinSystem} = (pkgsFor darwinSystem).nixpkgs-fmt;
        "x86_64-linux" = (pkgsFor "x86_64-linux").nixpkgs-fmt;
      };
    };
}
