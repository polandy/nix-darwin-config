# Host metrics for Prometheus (node_exporter), reachable only from an allowlist. See docs/user/ammi.md.
{ config, lib, ... }:

let
  cfg = config.my.nodeExporter;
in
{
  imports = [ ../pf-allowlist ];

  options.my.nodeExporter = {
    enable = lib.mkEnableOption "node_exporter as a boot daemon";
    port = lib.mkOption {
      type = lib.types.port;
      default = 9100;
    };
    allowedClientsFile = lib.mkOption {
      type = lib.types.path;
      default = "/etc/node-exporter/allowed-clients";
      description = "Host-local file (root-owned, not in git) with the clients that may reach the port, see `my.pfAllowlist`.";
    };
  };

  config = lib.mkIf cfg.enable {
    my.pfAllowlist.node-exporter = {
      inherit (cfg) port;
      clientsFile = cfg.allowedClientsFile;
    };

    # nix-darwin's module: a launchd daemon with KeepAlive under its own user.
    services.prometheus.exporters.node = {
      enable = true;
      listenAddress = "0.0.0.0";
      inherit (cfg) port;
      # Reads Intel's CPU power status; on Apple silicon it fails and logs an error on every scrape.
      disabledCollectors = [ "thermal" ];
    };
    # Listen only once the filter is loaded.
    launchd.daemons.prometheus-node-exporter.script = lib.mkBefore ''
      until [ -e ${config.my.pfAllowlist.node-exporter.loadedFile} ]; do /bin/sleep 2; done
    '';
  };
}
