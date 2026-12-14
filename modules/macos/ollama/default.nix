# Ollama LLM server at boot, without a login. See hosts/ammi/README.md.
{ config, lib, ... }:

let
  cfg = config.my.ollama;
  user = config.system.primaryUser;
  inherit (config.users.users.${user}) home;
in
{
  options.my.ollama = {
    enable = lib.mkEnableOption "Ollama server as a boot daemon";

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Listen address. Ollama has no authentication: anything that can reach
        this address can run, pull and delete models.
      '';
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 11434;
    };
    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { OLLAMA_KEEP_ALIVE = "10m"; };
      description = "Extra OLLAMA_* variables for `ollama serve`.";
    };
  };

  config = lib.mkIf cfg.enable {
    # Homebrew, not nixpkgs: the bottle links Homebrew's mlx-c, built with Metal
    # (nixpkgs builds mlx without Metal, see docs/dev/ai-server.md).
    homebrew.brews = [ "ollama" ];

    # The Homebrew bundle runs after launchd setup, so on the first switch the
    # daemon retries until the binary exists.
    launchd.daemons.ollama = {
      command = "/opt/homebrew/bin/ollama serve";
      environment = {
        HOME = home;
        OLLAMA_HOST = "${cfg.host}:${toString cfg.port}";
      } // cfg.environment;
      serviceConfig = {
        UserName = user;
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30;
        StandardOutPath = "${home}/Library/Logs/ollama.log";
        StandardErrorPath = "${home}/Library/Logs/ollama.log";
      };
    };
  };
}
