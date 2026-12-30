{ config, pkgs, lib, self, ... }:

{
  homebrew = {
    enable = true;
    onActivation.cleanup = "zap";
    casks = [
      "antigravity-cli"
      "claude-code"
    ];
  };
}
