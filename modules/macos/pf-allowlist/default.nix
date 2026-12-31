# Limits a TCP port to the clients in a host-local file, with a pf anchor per port. Used by ../ollama, ../comfyui, ../node-exporter and ../agent-account.
{ config, lib, pkgs, ... }:

let
  pfLoad = name: entry: pkgs.writeShellApplication {
    name = "${name}-pf-load";
    runtimeInputs = [ pkgs.gnugrep pkgs.coreutils ];
    runtimeEnv = {
      PFCTL = "/sbin/pfctl";
      # Sub-anchors of com.apple are evaluated by the stock /etc/pf.conf.
      ANCHOR = "com.apple/${name}";
      TABLE = "${lib.replaceStrings [ "-" ] [ "_" ] name}_clients";
      PORT = toString entry.port;
      CLIENTS_FILE = toString entry.clientsFile;
      LOADED_FILE = entry.loadedFile;
    };
    text = builtins.readFile ./clients.sh + builtins.readFile ./pf.sh + builtins.readFile ./pf-load.sh;
  };
in
{
  options.my.pfAllowlist = lib.mkOption {
    default = { };
    description = ''
      TCP ports that only loopback and the clients in a host-local file reach;
      everyone else gets a TCP reset. The job `<name>-pf` reloads the anchor
      `com.apple/<name>` every 5 minutes.
    '';
    type = lib.types.attrsOf (lib.types.submodule ({ name, ... }: {
      options = {
        port = lib.mkOption { type = lib.types.port; };
        clientsFile = lib.mkOption {
          type = lib.types.path;
          description = ''
            One IPv4 address or CIDR per line. The file and its directory must be
            owned by root and writable only by root; otherwise, or when the file
            is missing or empty, only loopback is allowed.
          '';
        };
        loadedFile = lib.mkOption {
          type = lib.types.str;
          readOnly = true;
          default = "/var/run/${name}-pf.loaded";
          description = "Holds the number of clients once the anchor is loaded; cleared at boot and when a load fails. The service must wait for it.";
        };
      };
    }));
  };

  config.launchd.daemons = lib.mapAttrs'
    (name: entry: lib.nameValuePair "${name}-pf" {
      command = "${pfLoad name entry}/bin/${name}-pf-load";
      serviceConfig = {
        RunAtLoad = true;
        # Reapplied in case something reloads the com.apple anchor.
        StartInterval = 300;
        StandardErrorPath = "/var/log/${name}-pf.log";
      };
    })
    config.my.pfAllowlist;
}
