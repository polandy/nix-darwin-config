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
    textfileDirectory = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/lib/node-exporter-textfile";
      description = ''
        Directory of `*.prom` files the exporter delivers too. Jobs of
        `system.primaryUser` write there, the exporter only reads. null: none.
      '';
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
      extraFlags = lib.optional (cfg.textfileDirectory != null) "--collector.textfile.directory=${cfg.textfileDirectory}";
    };
    # Before any daemon starts: the writer owns it, the exporter's user only reads.
    system.activationScripts.launchd.text = lib.mkIf (cfg.textfileDirectory != null) (lib.mkBefore ''
      /usr/bin/install -d -m 755 -o ${config.system.primaryUser} -g wheel ${lib.escapeShellArg cfg.textfileDirectory}
    '');
    # Listen only once the filter is loaded.
    launchd.daemons.prometheus-node-exporter.script = lib.mkBefore ''
      until [ -e ${config.my.pfAllowlist.node-exporter.loadedFile} ]; do /bin/sleep 2; done
    '';
  };
}
