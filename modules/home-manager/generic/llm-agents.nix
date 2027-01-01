{ pkgs, ... }:

{
  home.packages = [ pkgs.mistral-vibe ];

  programs.opencode.enable = true;
}
