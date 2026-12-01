{ config, pkgs, lib, self, ... }:

{
  homebrew = {
    taps = [
      "kvndrsslr/formulae"
      "nikitabobko/tap"
    ];
    brews = [
      "ifstat" # sketchybar network widget
      "mas" # needed for masApps
      "herdr"
    ];
    casks = [
      # Accessibility permission is tied to the binary path, which Nix changes on every update.
      "nikitabobko/tap/aerospace"
      "ghostty"
      "raycast"
      "utm"
      "visual-studio-code"
      "brave-browser"
      "stolendata-mpv"
      "firefox"
      "google-chrome"
      "logseq"
      "obsidian"
      "whatsapp"
      "font-sketchybar-app-font"
    ];
  };
}
