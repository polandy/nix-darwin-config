# Metrics of the AI server as a node_exporter textfile. See docs/user/ammi.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.ollama;
  user = config.system.primaryUser;
  inherit (config.users.users.${user}) home;
  directory = config.my.nodeExporter.textfileDirectory;
in
{
  imports = [ ../node-exporter ];

  options.my.ollama.metrics = {
    enable = lib.mkEnableOption "metrics of the Ollama server, delivered by node_exporter";
    intervalSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 30;
      description = "Seconds between two passes.";
    };
    clientNamesFile = lib.mkOption {
      type = lib.types.path;
      default = "/etc/ollama/client-names";
      description = ''
        Host-local file (root-owned, not in git) with one "address name" per
        line for the `client` label; names are [a-z0-9-]+. Loopback is
        "local", every other address "other".
      '';
    };
  };

  config = lib.mkIf (cfg.enable && cfg.metrics.enable) {
    assertions = [{
      assertion = config.my.nodeExporter.enable && directory != null;
      message = "my.ollama.metrics needs my.nodeExporter with a textfileDirectory.";
    }];

    my.nodeExporter.textfileDirectory = lib.mkDefault "/var/lib/node-exporter-textfile";

    # Homebrew: newer than nixpkgs' (docs/dev/ai-server.md).
    homebrew.brews = [ "macmon" ];

    launchd.daemons.ollama-metrics = {
      command = lib.escapeShellArgs [
        "${pkgs.python3}/bin/python3"
        "-I"
        "${./metrics.py}"
        "--log=${home}/Library/Logs/ollama.log"
        "--state=${home}/Library/Caches/ollama-metrics/state.json"
        "--output=${toString directory}/ollama.prom"
        "--client-names=${toString cfg.metrics.clientNamesFile}"
        "--api-url=http://127.0.0.1:${toString cfg.port}"
        "--macmon=/opt/homebrew/bin/macmon"
        "--sysctl=/usr/sbin/sysctl"
      ];
      serviceConfig = {
        UserName = user;
        RunAtLoad = true;
        StartInterval = cfg.metrics.intervalSeconds;
        StandardErrorPath = "${home}/Library/Logs/ollama-metrics.log";
      };
    };
  };
}
