# Ollama LLM server at boot, without a login. See docs/user/ammi.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.ollama;
  user = config.system.primaryUser;
  inherit (config.users.users.${user}) home;
  logFile = "${home}/Library/Logs/ollama.log";
  pfAnchor = "com.apple/ollama";
  # Cleared at boot; Ollama starts only once the filter is loaded.
  pfLoadedFile = "/var/run/ollama-pf.loaded";
  filtered = cfg.allowedClientsFile != null;
  gpuWiredLimitMb = lib.attrByPath [ "my" "headless" "gpuWiredLimitMb" ] null config;

  # Typed knobs first; `environment` overrides them.
  tunedEnv = lib.filterAttrs (_: v: v != null) {
    OLLAMA_CONTEXT_LENGTH = lib.mapNullable toString cfg.contextLength;
    OLLAMA_KEEP_ALIVE = cfg.keepAlive;
    OLLAMA_MAX_LOADED_MODELS = lib.mapNullable toString cfg.maxLoadedModels;
    OLLAMA_NUM_PARALLEL = lib.mapNullable toString cfg.numParallel;
    OLLAMA_KV_CACHE_TYPE = cfg.kvCacheType;
  };

  # Sub-anchors of com.apple are evaluated by the stock /etc/pf.conf.
  pfLoad = pkgs.writeShellApplication {
    name = "ollama-pf-load";
    runtimeInputs = [ pkgs.gnugrep pkgs.coreutils ];
    runtimeEnv = {
      PFCTL = "/sbin/pfctl";
      ANCHOR = pfAnchor;
      PORT = toString cfg.port;
      CLIENTS_FILE = toString cfg.allowedClientsFile;
      LOADED_FILE = pfLoadedFile;
    };
    text = builtins.readFile ./pf-load.sh;
  };

  serve = pkgs.writeShellScript "ollama-serve" (lib.optionalString filtered ''
    until [ -e ${pfLoadedFile} ]; do sleep 2; done
  '' + "exec /opt/homebrew/bin/ollama serve\n");

  logRotate = pkgs.writeShellApplication {
    name = "ollama-log-rotate";
    runtimeInputs = [ pkgs.coreutils pkgs.gzip ];
    runtimeEnv = {
      LOG_FILE = logFile;
      MAX_BYTES = toString (cfg.logRotation.maxSizeMb * 1024 * 1024);
      KEEP = toString cfg.logRotation.keep;
    };
    text = builtins.readFile ./log-rotate.sh;
  };

  checkScript = pkgs.writeShellApplication {
    name = "ollama-check";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.gnugrep pkgs.jq ];
    runtimeEnv = {
      PF_LOADED_FILE = if filtered then pfLoadedFile else "";
      PF_JOB = "system/${config.launchd.labelPrefix}.ollama-pf";
      CHECK_MODEL = toString cfg.defaultModel;
      WAIT_SECONDS = "60";
      LOAD_TIMEOUT_SECONDS = "300";
      LAUNCHCTL = "/bin/launchctl";
      SYSCTL = "/usr/sbin/sysctl";
      SLEEP = "${pkgs.coreutils}/bin/sleep";
      CLIENTS_FILE = toString cfg.allowedClientsFile;
      OLLAMA_URL = "http://127.0.0.1:${toString cfg.port}";
      GPU_WIRED_LIMIT_MB = if gpuWiredLimitMb == null then "" else toString gpuWiredLimitMb;
      LOG_FILE = logFile;
    };
    text = builtins.readFile ./check.sh;
  };
in
{
  options.my.ollama = {
    enable = lib.mkEnableOption "Ollama server as a boot daemon";

    host = lib.mkOption {
      type = lib.types.str;
      default = "127.0.0.1";
      description = ''
        Listen address. Ollama has no authentication: anything that can reach
        this address can run, pull and delete models. Pair a non-loopback
        address with `allowedClientsFile`.
      '';
    };
    port = lib.mkOption {
      type = lib.types.port;
      default = 11434;
    };

    allowedClientsFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      example = "/etc/ollama/allowed-clients";
      description = ''
        Host-local file (root-owned, not in git) with one IPv4 address or CIDR
        per line that may reach the port; everyone else gets a TCP reset (a pf
        anchor, reloaded every 5 minutes). Loopback is always allowed; a
        missing, empty or non-root file allows loopback only. Ollama starts
        only after the anchor loaded. null: no filter.
      '';
    };

    contextLength = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        OLLAMA_CONTEXT_LENGTH: default context when a request sets no num_ctx.
        null: Ollama picks by GPU memory (32k at 24 GB). The MLX runner treats
        it as a sizing hint; llama.cpp (GGUF) allocates it.
      '';
    };
    keepAlive = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "1h";
      description = "OLLAMA_KEEP_ALIVE: how long an idle model stays loaded (Ollama: 5m; \"-1\" forever).";
    };
    maxLoadedModels = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "OLLAMA_MAX_LOADED_MODELS: models kept loaded at once (Ollama: 3 per GPU).";
    };
    numParallel = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = ''
        OLLAMA_NUM_PARALLEL: parallel requests per model. null: the backend
        picks (MLX sizes it from free GPU memory).
      '';
    };
    kvCacheType = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum [ "f16" "q8_0" "q4_0" ]);
      default = null;
      description = ''
        OLLAMA_KV_CACHE_TYPE: K/V cache quantisation. Only the llama.cpp runner
        (GGUF models) honours it; MLX models ignore it.
      '';
    };

    defaultModel = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "qwen3.8:27b-mlx";
      description = ''
        The host's main model: `ollama-check --load` loads it and checks its
        GPU memory against the wired limit; local clients (opencode) default to it.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { OLLAMA_KV_CACHE_POLICY = "warm"; };
      description = "Extra OLLAMA_* variables for `ollama serve`; override the typed options.";
    };

    logRotation = {
      maxSizeMb = lib.mkOption {
        type = lib.types.ints.positive;
        default = 10;
        description = "Rotate ~/Library/Logs/ollama.log once it is larger (checked hourly).";
      };
      keep = lib.mkOption {
        type = lib.types.ints.positive;
        default = 5;
        description = "Number of gzipped old logs to keep.";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      # Homebrew: its mlx-c has Metal, nixpkgs' mlx not (docs/dev/ai-server.md).
      homebrew.brews = [ "ollama" ];

      environment.systemPackages = [ checkScript ];

      # First switch: launchd retries until the Homebrew bundle installed the binary.
      launchd.daemons.ollama = {
        command = "${serve}";
        environment = {
          HOME = home;
          OLLAMA_HOST = "${cfg.host}:${toString cfg.port}";
        } // tunedEnv // cfg.environment;
        serviceConfig = {
          UserName = user;
          RunAtLoad = true;
          KeepAlive = true;
          ThrottleInterval = 30;
          StandardOutPath = logFile;
          StandardErrorPath = logFile;
        };
      };

      # Not newsyslog: rename + signal would restart Ollama; the O_APPEND log allows truncation.
      launchd.daemons.ollama-log-rotate = {
        command = "${logRotate}/bin/ollama-log-rotate";
        serviceConfig = {
          UserName = user;
          StartInterval = 3600;
          StandardErrorPath = "${home}/Library/Logs/ollama-log-rotate.log";
        };
      };
    }

    (lib.mkIf filtered {
      launchd.daemons.ollama-pf = {
        command = "${pfLoad}/bin/ollama-pf-load";
        serviceConfig = {
          RunAtLoad = true;
          # Reapplied in case something reloads the com.apple anchor.
          StartInterval = 300;
          StandardErrorPath = "/var/log/ollama-pf.log";
        };
      };
    })
  ]);
}
