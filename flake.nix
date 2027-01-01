{
  description = "Andys nix-darwin system flake";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Locked apart from nixpkgs, for amba's coding CLIs only (modules/home-manager/generic/llm-agents.nix).
    nixpkgs-latest.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    nix-darwin.url = "github:LnL7/nix-darwin";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs";
    home-manager.url = "github:nix-community/home-manager";
    home-manager.inputs.nixpkgs.follows = "nixpkgs";
    sops-nix.url = "github:Mic92/sops-nix";
    sops-nix.inputs.nixpkgs.follows = "nixpkgs";
    system-manager.url = "github:numtide/system-manager";
    system-manager.inputs.nixpkgs.follows = "nixpkgs";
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
