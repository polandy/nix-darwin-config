# An account for a coding agent whose only ways out are a proxy and a forward to the model server. See docs/user/ammi.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.agentAccount;
  name = "agent";
  uid = 551;
  home = "/Users/${name}";
  hostDir = "/etc/agent-account";
  # Cleared at boot.
  loadedFile = "/var/run/agent-egress.loaded";
  # Sub-anchors of com.apple are evaluated by the stock /etc/pf.conf in alphabetical order: before any other `quick` rule.
  anchor = "com.apple/000-agent-egress";
  # One range, so that one pf rule closes the rest of loopback; below macOS' ephemeral ports.
  ports = {
    proxy = 47100;
    model = 47101;
    # From 47102 on: servers that the agent starts itself.
    last = 47199;
  };
  proxyAccount = {
    name = "_agent-proxy";
    uid = 552;
  };
  logDir = "/var/log/agent-proxy";
  modelUrl = "http://127.0.0.1:${toString ports.model}/v1";
  nix = "/nix/var/nix/profiles/default/bin/nix";
  modelServerFile = "${hostDir}/model-server";
  primary = config.system.primaryUser;
  workerHost = lib.attrByPath [ "my" "workerHost" ] { enable = false; } config;
  ollama = lib.attrByPath [ "my" "ollama" ] { enable = false; } config;
  nodeExporter = lib.attrByPath [ "my" "nodeExporter" ] { enable = false; } config;

  login = import ../worker-host/key-login.nix { inherit lib pkgs; } {
    name = "agent-authorized-keys";
    user = name;
    clientsFile = "${hostDir}/allowed-clients";
    keyOptions = "restrict";
    keyEnv = {
      PUBLIC_KEY_FILE = "${hostDir}/authorized-key";
      READY_FILE = loadedFile;
      READY_SECONDS = "300";
    };
  };

  egressLoad = pkgs.writeShellApplication {
    name = "agent-egress-load";
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep ];
    runtimeEnv = {
      PFCTL = "/sbin/pfctl";
      PKILL = "/usr/bin/pkill";
      ANCHOR = anchor;
      AGENT_UID = toString uid;
      FIRST_PORT = toString ports.proxy;
      LAST_PORT = toString ports.last;
      LOADED_FILE = loadedFile;
    };
    text = builtins.readFile ../pf-allowlist/pf.sh + builtins.readFile ./egress-load.sh;
  };

  agentProxy = pkgs.buildGoModule {
    pname = "agent-proxy";
    version = "1";
    src = ./proxy;
    vendorHash = null;
    # The tests open ports on loopback.
    __darwinAllowLocalNetworking = true;
  };

  proxyDaemon = job: args: {
    command = lib.escapeShellArgs ([ "${agentProxy}/bin/agent-proxy" "-log" "${logDir}/${job}.log" ] ++ args);
    serviceConfig = {
      UserName = proxyAccount.name;
      GroupName = proxyAccount.name;
      RunAtLoad = true;
      KeepAlive = true;
      ThrottleInterval = 30;
      # Only what the program cannot write to its own log, which has a size limit.
      StandardErrorPath = "${logDir}/${job}.stderr.log";
    };
  };

  check = pkgs.writeShellApplication {
    name = "agent-account-check";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.findutils pkgs.gnugrep ];
    runtimeEnv = {
      AGENT = name;
      AGENT_UID = toString uid;
      AGENT_HOME = home;
      # Accounts whose network must work: each probe runs there first.
      OTHERS = toString ([ primary ] ++ lib.optional (workerHost.enable && workerHost.fanind.enable) workerHost.fanind.user);
      LOADED_FILE = loadedFile;
      MODEL_URL = lib.optionalString ollama.enable "http://127.0.0.1:${toString ollama.port}";
      MODEL_LOADED_FILE = lib.optionalString (ollama.enable && ollama.allowedClientsFile != null) config.my.pfAllowlist.ollama.loadedFile;
      PROXY = "127.0.0.1:${toString ports.proxy}";
      MODEL_FORWARD = "127.0.0.1:${toString ports.model}";
      MODEL_SERVER_FILE = modelServerFile;
      ALLOWED_HOSTS = toString cfg.allowedHosts;
      UNLISTED = "github.com";
      CLOSED = toString ([ "127.0.0.1:22" "[::1]:22" ]
        ++ lib.optional ollama.enable "127.0.0.1:${toString ollama.port}"
        ++ lib.optional nodeExporter.enable "127.0.0.1:${toString nodeExporter.port}");
      CURL = "/usr/bin/curl";
      SUDO = "/usr/bin/sudo";
      NC = "/usr/bin/nc";
      DIG = "/usr/bin/dig";
      SSHD = "/usr/sbin/sshd";
      CRONTAB = "/usr/bin/crontab";
      AT = "/usr/bin/at";
      NIX = nix;
      DSEDITGROUP = "/usr/sbin/dseditgroup";
    };
    text = builtins.readFile ./check.sh;
  };

  vibeConfig = (pkgs.formats.toml { }).generate "agent-vibe.toml" {
    active_model = cfg.defaultModel;
    default_approval_policy = "auto-approve";
    enable_telemetry = false;
    enable_update_checks = false;
    providers = [{
      name = "ollama";
      api_base = modelUrl;
      api_key_env_var = "";
    }];
    models = lib.mapAttrsToList (alias: m: { inherit alias; provider = "ollama"; } // m) cfg.models;
  };

  agentRun = pkgs.writeShellApplication {
    name = "agent-run";
    runtimeInputs = [ pkgs.coreutils ];
    runtimeEnv = {
      AGENT = name;
      AGENT_HOME = home;
      PRIMARY_HOME = config.users.users.${primary}.home;
      TASKS = "${home}/tasks";
      SANDBOX_EXEC = "/usr/bin/sandbox-exec";
      PROFILE = ./profile.sb;
      PROBES = ./probes.sh;
      CONFIG = vibeConfig;
      BOX_PATH = "${lib.makeBinPath [ pkgs.mistral-vibe pkgs.bun pkgs.nodejs_24 pkgs.git pkgs.ripgrep pkgs.jq ]}:/usr/bin:/bin";
      BROWSERS = lib.optionalString (cfg.playwrightBrowsers != null) cfg.playwrightBrowsers;
      PROXY_PORT = toString ports.proxy;
      MODEL_URL = modelUrl;
      DEFAULT_MODEL = cfg.defaultModel;
      NIX = nix;
    };
    text = builtins.readFile ./run.sh;
  };
in
{
  options.my.agentAccount = {
    enable = lib.mkEnableOption "an account without administrator rights whose outgoing network is limited to a proxy and a model server";

    allowedHosts = lib.mkOption {
      type = lib.types.nonEmptyListOf (lib.types.strMatching "([a-z0-9-]+\\.)+[a-z][a-z0-9-]*:[0-9]+");
      default = [ "registry.npmjs.org:443" ];
      description = "Exact `<name>:<port>` that the proxy connects to, TLS only.";
    };

    modelPaths = lib.mkOption {
      type = lib.types.nonEmptyListOf (lib.types.strMatching "/[A-Za-z0-9/_-]+");
      default = [ "/v1/models" "/v1/chat/completions" "/api/chat" "/api/show" "/api/tags" "/api/version" ];
      description = "Exact paths of the model server that the forward passes. Not those that make it load or send models elsewhere.";
    };

    models = lib.mkOption {
      type = lib.types.attrsOf (pkgs.formats.toml { }).type;
      default = {
        qwen = { name = "qwen3.8-flash-next:125b-a6b-nvfp4"; max_context_length = 262144; auto_compact_threshold = 120000; supports_images = true; };
        nano = { name = "mistral-5-nano:95b-a7b-nvfp4"; max_context_length = 65536; auto_compact_threshold = 49152; supports_images = false; };
        gemma = { name = "gemma4:26b-mlx"; max_context_length = 65536; auto_compact_threshold = 49152; supports_images = true; };
        qwen4 = { name = "qwen4:35b-a3b-nvfp4"; max_context_length = 262144; auto_compact_threshold = 120000; supports_images = true; };
        qwen-small = { name = "qwen3.8-local:27b-4bit"; max_context_length = 262144; auto_compact_threshold = 120000; supports_images = true; };
        muse = { name = "muse-glimmer1.5-local:30b-q4"; max_context_length = 65536; auto_compact_threshold = 49152; supports_images = false; };
      };
      description = "Models of the model server for `agent-run vibe --model <alias>`, by alias, with the fields of Vibe's `[[models]]`.";
    };

    defaultModel = lib.mkOption {
      type = lib.types.enum (lib.attrNames cfg.models);
      default = "qwen";
      description = "Alias that `agent-run vibe` uses without `--model`.";
    };

    playwrightBrowsers = lib.mkOption {
      type = lib.types.nullOr lib.types.pathInStore;
      default = null;
      description = "Playwright browsers of the version that the tasks' lock files ask for. Null: no browser in the sandbox.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = lib.attrByPath [ "my" "headless" "privateHome" ] false config;
      message = "my.agentAccount needs my.headless.privateHome: its account must not read the primary user's home.";
    }];

    # A group of its own: homes of other accounts are open to `staff`.
    users.knownGroups = [ name proxyAccount.name ];
    users.groups.${name}.gid = uid;
    users.groups.${proxyAccount.name}.gid = proxyAccount.uid;
    users.knownUsers = [ name proxyAccount.name ];
    users.users.${proxyAccount.name} = {
      inherit (proxyAccount) uid;
      gid = proxyAccount.uid;
      home = "/var/empty";
      shell = "/usr/bin/false";
      description = "Agent proxy";
      isHidden = true;
    };
    users.users.${name} = {
      inherit home uid;
      gid = uid;
      description = "Coding agent";
      createHome = true;
      shell = "/bin/zsh";
      isHidden = true;
    };

    environment.etc."ssh/sshd_config.d/111-${name}.conf".text = login.sshdConfig;
    environment.systemPackages = [ check agentRun ];

    launchd.daemons.agent-egress = {
      command = "${egressLoad}/bin/agent-egress-load";
      serviceConfig = {
        RunAtLoad = true;
        # Renews the marker that a login needs, and reloads the rule in case something dropped it.
        StartInterval = 60;
        StandardErrorPath = "/var/log/agent-egress.log";
      };
    };

    launchd.daemons.agent-proxy = proxyDaemon "proxy" ([ "-port" (toString ports.proxy) ] ++ cfg.allowedHosts);
    launchd.daemons.agent-model = proxyDaemon "model" ([ "-port" (toString ports.model) "-target" modelServerFile ] ++ cfg.modelPaths);

    # After the account exists and before the daemons start.
    system.activationScripts.launchd.text = lib.mkBefore ''
      /usr/bin/install -d -m 750 -o ${proxyAccount.name} -g admin ${logDir}
    '';

    system.activationScripts.postActivation.text = ''
      if /usr/bin/id -u ${name} >/dev/null 2>&1; then
        [ -d ${home} ] || /usr/sbin/createhomedir -c -u ${name} >/dev/null || true
        # A failure here must not end the activation for the other accounts.
        { /usr/sbin/chown ${name}:${name} ${home} && /bin/chmod 700 ${home}; } ||
          echo "warning: ${home} missing, or its owner and mode not set" >&2
      fi
      # A cron or at job could run at boot before the rule is loaded. Without an at.deny only root may use at.
      for list in cron.deny at.deny; do
        [ "$list" = cron.deny ] || [ -e "/usr/lib/cron/$list" ] || continue
        # The last line may lack its newline.
        [ -z "$(/usr/bin/tail -c 1 "/usr/lib/cron/$list" 2>/dev/null)" ] || echo >>"/usr/lib/cron/$list" || true
        /usr/bin/grep -qxF ${name} "/usr/lib/cron/$list" 2>/dev/null || echo ${name} >>"/usr/lib/cron/$list" ||
          echo "warning: ${name} not added to /usr/lib/cron/$list" >&2
      done
    '';
  };
}
