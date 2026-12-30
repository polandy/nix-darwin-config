# Coding workers (Claude Code): toolchains, PATH, limits, Docker, worker-check. See docs/user/ammi.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.workerHost;
  user = config.system.primaryUser;

  # Stable paths: a running hc core keeps its PATH across switches.
  wrapperDir = ".local/share/worker-host/bin";
  # For the shell to expand: each account has its own.
  pathDirs = [ "$HOME/${wrapperDir}" "$HOME/.local/share/mise/shims" ];
  quotedPathDirs = lib.concatMapStringsSep " " (dir: ''"${dir}"'') pathDirs;
  accounts = [ user ] ++ lib.optional cfg.fanind.enable cfg.fanind.user;

  exporter = lib.attrByPath [ "my" "nodeExporter" ] { enable = false; } config;

  limits = {
    GOMAXPROCS = toString cfg.maxProcs;
    GOMEMLIMIT = "${toString cfg.goMemLimitMb}MiB";
    NODE_OPTIONS = "--max-old-space-size=${toString cfg.nodeHeapMb}";
    VITEST_MAX_WORKERS = toString cfg.maxProcs;
  };

  # Everything a worker starts inherits the priority.
  claude = pkgs.writeShellScript "claude" ''
    exec /usr/bin/nice -n ${toString cfg.niceness} /opt/homebrew/bin/claude "$@"
  '';

  check = pkgs.writeShellApplication {
    name = "worker-check";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.findutils pkgs.gawk pkgs.gh pkgs.git pkgs.jq ];
    runtimeEnv = {
      MAX_WORKERS = toString cfg.maxWorkers;
      WARN_SESSIONS = toString cfg.warnSessions;
      TOOLS = lib.concatStringsSep " " ([ "claude" "hc" "git" "gh" "jq" "shellcheck" "gitleaks" "make" "mise" ] ++ lib.optionals cfg.containers.enable [ "docker" "colima" ] ++ cfg.commands);
      EXPECT_ENV = lib.concatStringsSep " " (lib.mapAttrsToList (name: value: "${name}=${value}") limits);
      # Below the home directory of the account that runs the check.
      WORKER_CLAUDE = "${wrapperDir}/claude";
      CLAUDE = "/opt/homebrew/bin/claude";
      # Apple's: the ones that know UseKeychain, and that git on macOS signs with.
      SSH = "/usr/bin/ssh";
      SSH_KEYGEN = "/usr/bin/ssh-keygen";
      PS = "/bin/ps";
    } // lib.optionalAttrs exporter.enable {
      EXPORTER_URL = "http://127.0.0.1:${toString exporter.port}";
      EXPORTER_PF_LOADED = config.my.pfAllowlist.node-exporter.loadedFile;
      EXPORTER_CLIENTS = toString exporter.allowedClientsFile;
      FIREWALL = "/usr/libexec/ApplicationFirewall/socketfilterfw";
    } // cfg.checkEnv;
    text = builtins.readFile ./check.sh;
  };
in
{
  imports = [ ./containers.nix ./fanind.nix ./go-cache.nix ];

  options.my.workerHost = {
    enable = lib.mkEnableOption "what coding workers (Claude Code) need, with limits per process";

    maxWorkers = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "Claude sessions working at the same time that the memory is planned for. Not enforced.";
    };
    warnSessions = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2 * cfg.maxWorkers;
      defaultText = lib.literalExpression "2 * maxWorkers";
      description = "Open Claude sessions, idle ones included, above which worker-check warns.";
    };
    checkEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      internal = true;
      description = "What worker-check expects of optional parts, as environment variables.";
    };

    tools = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = {
        go = "1.27";
        node = "24";
        bun = "1.4";
        golangci-lint = "2.12";
      };
      description = ''
        mise's global toolchains, replacing the generic ones. A project's own
        pin (mise.toml, go.mod, .node-version, packageManager) wins and is
        installed on first use.
      '';
    };
    commands = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "go" "gofmt" "node" "npm" "npx" "bun" "golangci-lint" ];
      description = "Commands of `tools` that worker-check looks for on the PATH.";
    };

    maxProcs = lib.mkOption {
      type = lib.types.ints.positive;
      default = 4;
      description = "GOMAXPROCS and VITEST_MAX_WORKERS: parallel compile and test processes.";
    };
    goMemLimitMb = lib.mkOption {
      type = lib.types.ints.positive;
      default = 2048;
      description = "GOMEMLIMIT per Go process: a soft limit, the garbage collector works harder near it.";
    };
    nodeHeapMb = lib.mkOption {
      type = lib.types.ints.positive;
      default = 3072;
      description = "Old-space heap of each Node process; Node aborts above it.";
    };
    niceness = lib.mkOption {
      type = lib.types.ints.between 0 20;
      default = 10;
      description = "CPU priority of Claude Code and everything it starts (0 normal, 20 lowest).";
    };
  };

  config = lib.mkIf cfg.enable {
    environment = {
      variables = limits;
      # Through set-environment, so also for `ssh host <command>` and what hc starts. mise before Homebrew, which may bring its own node.
      systemPath = lib.mkMerge [
        (lib.mkBefore pathDirs)
        (lib.mkOrder 1100 [ "/opt/homebrew/bin" ])
      ];
      # bash and make: the projects' scripts need newer ones than macOS ships.
      systemPackages = [ check pkgs.bash pkgs.gnumake pkgs.gnugrep pkgs.gawk pkgs.shellcheck pkgs.gitleaks ];
    };

    home-manager.users = lib.genAttrs accounts (_: { config, lib, ... }: {
      imports = [ ../../home-manager/generic/claude-code ];
      # An unattended worker hangs at a prompt.
      my.claudeCode.askBeforeChanges = false;

      home.file."${wrapperDir}/claude".source = claude;
      home.activation.workerDirs = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run mkdir -p "$HOME/dev/worktrees" "$HOME/Library/Logs"
      '';

      programs.mise.globalConfig = {
        tools = lib.mkForce cfg.tools;
        settings = {
          idiomatic_version_file_enable_tools = [ "go" "node" "bun" ];
          # A mise.toml with [env], tasks or templates is refused until trusted; nobody answers for an unattended worker.
          trusted_config_paths = map (dir: "${config.home.homeDirectory}/${dir}") [ "dev" ".worktrees" ];
        };
      };

      # `brew shellenv` puts Homebrew first again; mise's activation comes later and still wins.
      programs.fish.shellInit = lib.mkAfter ''
        fish_add_path --path --prepend --move ${quotedPathDirs}
      '';
      programs.zsh.initContent = lib.mkOrder 560 ''
        typeset -U path
        path=(${quotedPathDirs} $path)
      '';
    });
  };
}
