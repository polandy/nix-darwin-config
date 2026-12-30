# ComfyUI (image generation) at boot, reachable only from an allowlist. See docs/user/comfyui.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.comfyui;
  name = "_comfyui";
  uid = 553;
  logFile = "${cfg.dataDir}/comfyui.log";
  allowlist = config.my.pfAllowlist.comfyui;

  fileOf = model: "${model.folder}/${baseNameOf model.url}";
  modelsEnv = {
    MODELS_FILE = pkgs.writeText "comfyui-model-list" (lib.concatMapStrings (m: "${m.sha256} ${m.folder} ${m.url}\n") cfg.models);
    MODELS_DIR = "${cfg.dataDir}/models";
  };

  serve = pkgs.writeShellScript "comfyui-serve" ''
    until [ -e ${allowlist.loadedFile} ]; do /bin/sleep 2; done
    exec ${lib.escapeShellArgs [
      (lib.getExe pkgs.comfyui)
      "--listen"
      "0.0.0.0"
      "--port"
      (toString cfg.port)
      "--base-directory"
      cfg.dataDir
      "--disable-all-custom-nodes"
      "--offline"
      # Keeps only the last workflow's results; the default cache grows until the Mac runs short of memory.
      "--cache-classic"
    ]}
  '';

  logRotate = import ../log-rotate.nix pkgs {
    name = "comfyui-log-rotate";
    maxSizeMb = 10;
    keep = 5;
  };

  outputPrune = pkgs.writeShellApplication {
    name = "comfyui-output-prune";
    runtimeInputs = [ pkgs.findutils ];
    runtimeEnv = {
      OUTPUT_DIR = "${cfg.dataDir}/output";
      MAX_AGE_DAYS = toString cfg.outputMaxAgeDays;
    };
    text = builtins.readFile ./output-prune.sh;
  };

  fetchModels = pkgs.writeShellApplication {
    name = "comfyui-models";
    runtimeInputs = [ pkgs.coreutils pkgs.curl ];
    runtimeEnv = modelsEnv // {
      RUN_AS = name;
      SUDO = "/usr/bin/sudo";
    };
    text = builtins.readFile ./models.sh;
  };

  check = pkgs.writeShellApplication {
    name = "comfyui-check";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.gnugrep pkgs.jq ];
    runtimeEnv = modelsEnv // {
      PF_LOADED_FILE = allowlist.loadedFile;
      PF_JOB = "system/${config.launchd.labelPrefix}.comfyui-pf";
      CLIENTS_FILE = toString cfg.allowedClientsFile;
      COMFYUI_URL = "http://127.0.0.1:${toString cfg.port}";
      LOG_FILE = logFile;
      WAIT_SECONDS = "120";
      LAUNCHCTL = "/bin/launchctl";
      SLEEP = "${pkgs.coreutils}/bin/sleep";
    };
    text = builtins.readFile ../pf-allowlist/check-lib.sh + builtins.readFile ./check.sh;
  };
in
{
  imports = [ ../pf-allowlist ];

  options.my.comfyui = {
    enable = lib.mkEnableOption "ComfyUI as a boot daemon under an account of its own";

    port = lib.mkOption {
      type = lib.types.port;
      default = 8188;
    };

    allowedClientsFile = lib.mkOption {
      type = lib.types.path;
      example = "/etc/ollama/allowed-clients";
      description = ''
        Host-local file (root-owned, not in git) with the clients that may reach
        the port, see `my.pfAllowlist`. Required: ComfyUI has no login.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/comfyui";
      description = "Models, images, uploads, settings and log. Readable for administrators, writable only for the service.";
    };

    models = lib.mkOption {
      default = [ ];
      description = "Models that `comfyui-models` fetches and `comfyui-check` verifies. One removed here stays on disk.";
      type = lib.types.listOf (lib.types.submodule {
        options = {
          url = lib.mkOption {
            type = lib.types.strMatching "https://[^[:space:]?]+";
            description = "Pinned to a commit, not to a branch. Its last part becomes the file name.";
          };
          sha256 = lib.mkOption {
            type = lib.types.strMatching "[0-9a-f]{64}";
          };
          folder = lib.mkOption {
            type = lib.types.strMatching "[a-z0-9_]+";
            example = "diffusion_models";
            description = "Folder below `models/`; it decides in which node ComfyUI offers the file.";
          };
        };
      });
    };

    outputMaxAgeDays = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = 30;
      description = "Delete images in ComfyUI's output folder once they are older. null: keep them.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = lib.allUnique (map fileOf cfg.models);
      message = "my.comfyui.models: two models have the same folder and file name.";
    }];

    my.pfAllowlist.comfyui = {
      inherit (cfg) port;
      clientsFile = cfg.allowedClientsFile;
    };

    users.knownGroups = [ name ];
    users.groups.${name}.gid = uid;
    users.knownUsers = [ name ];
    users.users.${name} = {
      inherit uid;
      gid = uid;
      home = cfg.dataDir;
      shell = "/usr/bin/false";
      description = "ComfyUI";
      isHidden = true;
    };

    # After the account exists and before the daemon starts.
    system.activationScripts.launchd.text = lib.mkBefore ''
      /usr/bin/install -d -m 750 -o ${name} -g admin ${lib.escapeShellArg cfg.dataDir}
    '';

    environment.systemPackages = [ fetchModels check ];

    launchd.daemons = {
      comfyui = {
        command = "${serve}";
        environment.HOME = cfg.dataDir;
        serviceConfig = {
          UserName = name;
          RunAtLoad = true;
          KeepAlive = true;
          ThrottleInterval = 30;
          StandardOutPath = logFile;
          StandardErrorPath = logFile;
        };
      };

      comfyui-log-rotate = {
        command = "${logRotate}/bin/comfyui-log-rotate ${lib.escapeShellArg logFile}";
        serviceConfig = {
          UserName = name;
          StartInterval = 3600;
          StandardErrorPath = "${cfg.dataDir}/comfyui-log-rotate.log";
        };
      };

      comfyui-output-prune = lib.mkIf (cfg.outputMaxAgeDays != null) {
        command = "${outputPrune}/bin/comfyui-output-prune";
        serviceConfig = {
          UserName = name;
          StartInterval = 86400;
          RunAtLoad = true;
          StandardErrorPath = "${cfg.dataDir}/comfyui-output-prune.log";
        };
      };
    };
  };
}
