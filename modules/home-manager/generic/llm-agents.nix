{ pkgs, nixpkgs-latest, ... }:

let
  latest = nixpkgs-latest.legacyPackages.${pkgs.stdenv.hostPlatform.system};
in
{
  home.packages = [ latest.mistral-vibe ];

  programs.opencode = {
    enable = true;
    package = latest.opencode;
  };
}
