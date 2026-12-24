{ config, lib, pkgs, ... }:

let
  cfg = config.llm;
  inherit (import ./sockets.nix { inherit cfg pkgs; }) sandboxSocket openrouterSocket;
  unit = "oc-openrouter";
  # Stand-in when the key file is missing, so the start script can name the file.
  missing = "missing";
  start = pkgs.writeShellApplication {
    name = unit;
    runtimeInputs = [ pkgs.caddy pkgs.coreutils ];
    text = ''
      # Exit 78 (configuration error): systemd does not retry.
      key=$(cat "$CREDENTIALS_DIRECTORY/key")
      if [[ $key == ${missing} ]]; then
        echo "${unit}: ${cfg.sandbox.keyFile} is missing, see docs/user/coolermaster-host-local-files.md" >&2
        exit 78
      fi
      if ! [[ $key =~ ^[[:graph:]]+$ ]] || (( $(wc -l <"$CREDENTIALS_DIRECTORY/key") > 1 )); then
        echo "${unit}: ${cfg.sandbox.keyFile} must hold the key on one line and nothing else" >&2
        exit 78
      fi
      exec caddy run --adapter caddyfile --config "$1"
    '';
  };
  # fd/3 is systemd's socket; the log filter drops the request (with its headers) from error lines.
  caddyfile = pkgs.writeText "${unit}.Caddyfile" ''
    {
    	admin off
    	auto_https off
    	persist_config off
    	log {
    		format filter {
    			wrap json
    			fields {
    				request delete
    			}
    		}
    	}
    }

    http:// {
    	bind fd/3
    	@chat {
    		method POST
    		path /api/v1/chat/completions
    	}
    	handle @chat {
    		# Always exactly this path, without a query.
    		rewrite /api/v1/chat/completions?
    		reverse_proxy https://openrouter.ai {
    			header_up Host openrouter.ai
    			header_up Authorization "Bearer {file.{$CREDENTIALS_DIRECTORY}/key}"
    			header_up -X-Forwarded-*
    		}
    	}
    	respond 403
    }
  '';
in
{
  config = lib.mkIf cfg.enable {
    # One service for all connections; it restarts without replacing the socket.
    systemd.sockets.${unit} = sandboxSocket openrouterSocket null // {
      description = "OpenRouter socket for the opencode sandbox (chat API only)";
    };

    # tests/oc-openrouter.py runs this ExecStart (wired in sandbox.nix, together with inner).
    systemd.services.${unit} = {
      description = "Reverse proxy that adds the OpenRouter key for the opencode sandbox";
      requires = [ "${unit}.socket" ];
      after = [ "network.target" "${unit}.socket" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        XDG_DATA_HOME = "/var/lib/${unit}";
        XDG_CONFIG_HOME = "/var/lib/${unit}";
        SSL_CERT_FILE = "/etc/ssl/certs/ca-certificates.crt";
      };
      serviceConfig = {
        # Caddy reports ready, so a restart with a bad key fails instead of returning early.
        Type = "notify";
        ExecStart = "${start}/bin/${unit} ${caddyfile}";
        # SetCredential is the default when the file is missing.
        LoadCredential = "key:${cfg.sandbox.keyFile}";
        SetCredential = "key:${missing}";
        DynamicUser = true;
        StateDirectory = unit;
        LimitCORE = 0;
        NoNewPrivileges = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectProc = "invisible";
        PrivateTmp = true;
        PrivateDevices = true;
        CapabilityBoundingSet = "";
        RestrictAddressFamilies = "AF_INET AF_INET6 AF_UNIX";
        Restart = "on-failure";
        RestartPreventExitStatus = 78;
      };
    };
  };
}
