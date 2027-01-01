# An account for a coding agent whose only ways out are services of another account: a proxy, a forward to the model server and one that reads the web. See docs/user/ammi.md.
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
    research = 47102;
    # The rest: servers that the agent starts itself.
    opencode = 47110;
    # Ten for each open task (docs/dev/agent-tasks.md).
    tasks = 47120;
    last = 47199;
    # Outside of the range, so closed to the agent; also in profile.sb and probes.sh.
    wayIn = 47200;
    # To be the door's way to GitHub.
    doorProxy = 47201;
  };
  proxyAccount = {
    name = "_agent-proxy";
    uid = 552;
  };
  logDir = "/var/log/agent-proxy";
  # The agent can read this one, so it opens nothing from outside.
  passwordFile = "${hostDir}/opencode-password";
  wayInPasswordFile = "${hostDir}/way-in-password";
  opencodeLogDir = "/var/log/agent-opencode";
  # Also the name of the pf anchor.
  wayIn = "agent-opencode-in";
  researchUrl = "http://127.0.0.1:${toString ports.research}/mcp";
  searchServerFile = "${hostDir}/search-server";
  refusedNamesFile = "${hostDir}/refused-names";
  modelUrl = "http://127.0.0.1:${toString ports.model}/v1";
  # The folders of the two kinds of sandbox (docs/dev/agent-tasks.md), each name only here.
  folders = {
    OPENCODE_DIR = "${home}/opencode";
    EXPERIMENTS_DIR = "${home}/experiments";
    PROJECTS = "projects";
    WORKTREES = "worktrees";
    SERVER_HOME = "opencode-home";
    CODE = "code";
    TASK_HOME = "home";
    RESULTS = "results";
    VIBE = "vibe-home";
    BASE_COMMITS = "base-commits";
    SCRATCH = "tmp";
    # In each clone, to the project's folder of worktrees.
    WORKTREE_LINK = ".git/opencode-worktrees";
  };
  projectFolders = {
    PROJECTS_DIR = "${folders.OPENCODE_DIR}/${folders.PROJECTS}";
    WORKTREES_DIR = "${folders.OPENCODE_DIR}/${folders.WORKTREES}";
  };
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
    vendorHash = "sha256-gcnowoXyMKEBIkGNGbtpRI9uIDTKefmFHhLKP4meqhg=";
    # The tests open ports on loopback.
    __darwinAllowLocalNetworking = true;
  };

  agentDoor = pkgs.buildGoModule {
    pname = "agent-door";
    version = "1";
    src = ./door;
    vendorHash = "sha256-9gTjOPk7+631t3IVuX8HRSDqFwhqoLskv7adxKBIL6Q=";
    nativeCheckInputs = [ pkgs.gitMinimal ];
    __darwinAllowLocalNetworking = true;
  };

  doorPeek = pkgs.runCommandCC "door-peek" { } ''
    mkdir -p $out/bin
    $CC -Wall -Werror -o $out/bin/door-peek ${./door-sandbox/peek.c}
  '';

  doorSandbox = pkgs.writeShellApplication {
    name = "door-sandbox";
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep doorPeek ];
    runtimeEnv = {
      SANDBOX_EXEC = "/usr/bin/sandbox-exec";
      PKILL = "/usr/bin/pkill";
      PS = "/bin/ps";
      GIT = lib.getExe pkgs.gitMinimal;
      CA_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      PROFILES = ./door-sandbox;
      # The sandbox compares resolved paths: no /var, no /etc.
      DOOR = "/private/var/db/agent-door";
      SPOOL = "/private/var/spool/agent-door";
      SETTINGS = "/private${hostDir}";
      PROXY_PORT = toString ports.doorProxy;
    };
    text = builtins.readFile ./door-sandbox/door-sandbox.sh;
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
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.findutils pkgs.gnugrep pkgs.gnused ];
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
      # A public name of 127.0.0.1.
      INSIDE_NAME = "localtest.me";
      CLOSED = toString ([ "127.0.0.1:22" "[::1]:22" ]
        ++ lib.optional ollama.enable "127.0.0.1:${toString ollama.port}"
        ++ lib.optional cfg.opencode.enable "127.0.0.1:${toString ports.wayIn}"
        ++ lib.optional nodeExporter.enable "127.0.0.1:${toString nodeExporter.port}");
      OPENCODE = lib.optionalString cfg.opencode.enable "127.0.0.1:${toString ports.opencode}";
      RESEARCH = lib.optionalString cfg.research.enable researchUrl;
      REFUSED_NAMES_FILE = refusedNamesFile;
      SEARCH_SERVER_FILE = searchServerFile;
      LIMIT_SECONDS = "61";
      WAY_IN = "127.0.0.1:${toString ports.wayIn}";
      WAY_IN_LOADED_FILE = lib.optionalString cfg.opencode.enable config.my.pfAllowlist.${wayIn}.loadedFile;
      PASSWORD_FILE = passwordFile;
      WAY_IN_PASSWORD_FILE = wayInPasswordFile;
      PROXY_ACCOUNT = proxyAccount.name;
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

  vibeConfig = (pkgs.formats.toml { }).generate "agent-vibe.toml" ({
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
    # Goes out directly, which cannot work.
    disabled_tools = [ "web_fetch" ];
  } // lib.optionalAttrs cfg.research.enable {
    mcp_servers = [{ name = "web"; transport = "streamable-http"; url = researchUrl; }];
  });

  taskInstall = pkgs.writeShellApplication {
    name = "task-install";
    runtimeInputs = [ pkgs.bun pkgs.nodejs_24 ];
    runtimeEnv.PROXY_PORT = toString ports.proxy;
    text = builtins.readFile ./task-install.sh;
  };

  taskStart = pkgs.writeShellApplication {
    name = "task-start";
    runtimeInputs = [ pkgs.coreutils pkgs.gnused pkgs.git pkgs.flock taskInstall ];
    runtimeEnv = {
      FIRST_PORT = toString ports.tasks;
      SLOTS = "4";
    } // projectFolders;
    text = builtins.readFile ./task-start.sh;
  };

  # task-new and task-remove: for an app that cannot make worktrees.
  taskCommand = name: pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ pkgs.coreutils pkgs.gnugrep pkgs.git taskStart ];
    runtimeEnv = projectFolders;
    text = builtins.readFile ./task-checkout.sh + builtins.readFile (./. + "/${name}.sh");
  };

  openTasks = pkgs.writeShellApplication {
    name = "open-tasks";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.git pkgs.jq ];
    text = builtins.readFile ./open-tasks.sh;
  };

  # Everything opencode reads as its own settings; read-only, because it is in the store.
  opencodeConfig = pkgs.linkFarm "agent-opencode-config" {
    "opencode.json" = (pkgs.formats.json { }).generate "opencode.json" ({
      update = "disable";
      share = "disabled";
      # Prompts on a timer would outlive the session that made them.
      automations = false;
      websearch = false;
      model = "studio/${cfg.defaultModel}";
      # One setting for all projects, relative to the main checkout: a link that agent-run makes there.
      worktree.directory = folders.WORKTREE_LINK;
      # The sandbox and pf are the wall. Denied is only what goes out directly, which cannot work: a tool that is always denied is not offered.
      permissions = [
        { action = "*"; resource = "*"; effect = "allow"; }
        { action = "webfetch"; resource = "*"; effect = "deny"; }
        { action = "websearch"; resource = "*"; effect = "deny"; }
      ];
      policies = [
        { action = "provider.use"; resource = "*"; effect = "deny"; }
        { action = "provider.use"; resource = "studio"; effect = "allow"; }
      ];
      providers.studio = {
        name = "Studio";
        package = "@opencode/ai/providers/openai-compatible";
        settings.baseURL = modelUrl;
        models = lib.mapAttrs
          (_: m: {
            # Shown in the app; the alias stays the id.
            inherit (m) name;
            modelID = m.name;
            capabilities = {
              tools = true;
              input = [ "text" ] ++ lib.optional m.supports_images "image";
              output = [ "text" ];
            };
            limit = {
              context = m.max_context_length;
              output = lib.min 32768 (m.max_context_length / 4);
            };
          })
          cfg.models;
      };
    } // lib.optionalAttrs cfg.research.enable {
      mcp.servers.web = {
        type = "remote";
        url = researchUrl;
        oauth = false;
        protocol = "legacy";
        # As tools of their own, not through one that runs code.
        codemode = false;
      };
    });
    "plugins/task-env.js" = pkgs.replaceVars ./task-env.js { worktrees = projectFolders.WORKTREES_DIR; };
    "AGENTS.md" = pkgs.writeText "AGENTS.md" (builtins.replaceStrings [ "@projects@" "@worktrees@" "@internet@" ]
      [ folders.PROJECTS folders.WORKTREES (lib.trim (if cfg.research.enable then builtins.readFile ./opencode-web.md else "- There is no internet.")) ]
      (builtins.readFile ./opencode-agents.md));
  };

  boxPath = "${lib.makeBinPath ([ pkgs.mistral-vibe pkgs.bun pkgs.nodejs_24 pkgs.git pkgs.ripgrep pkgs.jq pkgs.go pkgs.golangci-lint taskInstall ] ++ lib.optionals cfg.opencode.enable [ pkgs.opencode taskStart (taskCommand "task-new") (taskCommand "task-remove") ])}:/usr/bin:/bin";

  # Read by each bash that is not interactive, after its login files: macOS' /etc/profile puts the system's directories first.
  loginEnv = pkgs.writeText "agent-login-env" ''
    if shopt -q login_shell; then PATH=${boxPath}:$PATH; fi
  '';

  agentRun = pkgs.writeShellApplication {
    name = "agent-run";
    runtimeInputs = [ pkgs.coreutils ];
    runtimeEnv = {
      AGENT = name;
      AGENT_HOME = home;
      PRIMARY_HOME = config.users.users.${primary}.home;
      OPEN_TASKS = lib.getExe openTasks;
      SANDBOX_EXEC = "/usr/bin/sandbox-exec";
      ZSH = "/bin/zsh";
      LOGIN_ENV = loginEnv;
      PROFILE = ./profile.sb;
      PROBES = ./probes.sh;
      CONFIG = vibeConfig;
      BOX_PATH = boxPath;
      BROWSERS = lib.optionalString (cfg.playwrightBrowsers != null) cfg.playwrightBrowsers;
      PROXY_PORT = toString ports.proxy;
      MODEL_URL = modelUrl;
      DEFAULT_MODEL = cfg.defaultModel;
      NIX = nix;
      OPENCODE_CONFIG = lib.optionalString cfg.opencode.enable opencodeConfig;
      OPENCODE_PORT = toString ports.opencode;
      PASSWORD_FILE = passwordFile;
      LOADED_FILE = loadedFile;
    } // folders;
    text = builtins.readFile ./run.sh;
  };
in
{
  imports = [ ../pf-allowlist ];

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

    opencode.enable = lib.mkEnableOption "an OpenCode server in the sandbox, reachable from the addresses in ${hostDir}/opencode-clients";

    research.enable = lib.mkEnableOption "web search and pages as text for the agent, through a service outside of the sandbox";

    doorPackage = lib.mkOption {
      type = lib.types.package;
      default = agentDoor;
      defaultText = lib.literalMD "the program in `door/`";
      readOnly = true;
      description = "The door's checks (docs/dev/agent-tasks.md). Nothing runs it yet.";
    };

    doorSandbox = lib.mkOption {
      type = lib.types.package;
      default = doorSandbox;
      defaultText = lib.literalMD "the script in `door-sandbox/`";
      readOnly = true;
      description = "macOS' sandbox for the door's check and git (docs/dev/agent-tasks.md). Nothing runs it yet.";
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
    users.groups.${name} = {
      gid = uid;
      # For the password of the OpenCode server.
      members = lib.optional cfg.opencode.enable proxyAccount.name;
    };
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

    launchd.daemons.agent-research = lib.mkIf cfg.research.enable (proxyDaemon "research" [
      "-port"
      (toString ports.research)
      "-refused-names"
      refusedNamesFile
      "-search"
      searchServerFile
      "-roots"
      "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
    ]);

    launchd.daemons.agent-opencode = lib.mkIf cfg.opencode.enable {
      command = "${agentRun}/bin/agent-run serve";
      serviceConfig = {
        UserName = name;
        GroupName = name;
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30;
        # Only what agent-run says; the server's own output stays in the sandbox.
        StandardErrorPath = "${opencodeLogDir}/serve.log";
      };
    };
    my.pfAllowlist = lib.mkIf cfg.opencode.enable {
      ${wayIn} = { port = ports.wayIn; clientsFile = "${hostDir}/opencode-clients"; };
    };
    launchd.daemons.${wayIn} = lib.mkIf cfg.opencode.enable (proxyDaemon "opencode-in" [
      "-port"
      (toString ports.wayIn)
      "-server"
      "127.0.0.1:${toString ports.opencode}"
      "-ready"
      config.my.pfAllowlist.${wayIn}.loadedFile
      "-password"
      wayInPasswordFile
      "-server-password"
      passwordFile
      "-agent-group"
      (toString uid)
    ]);

    # After the account exists and before the daemons start.
    system.activationScripts.launchd.text = lib.mkBefore ''
      /usr/bin/install -d -m 750 -o ${proxyAccount.name} -g admin ${logDir}
      ${lib.optionalString cfg.opencode.enable "/usr/bin/install -d -m 750 -o ${name} -g admin ${opencodeLogDir}"}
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
