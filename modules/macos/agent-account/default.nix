# An account for a coding agent that reaches nothing but loopback. See docs/user/ammi.md.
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
  primary = config.system.primaryUser;
  workerHost = lib.attrByPath [ "my" "workerHost" ] { enable = false; } config;
  ollama = lib.attrByPath [ "my" "ollama" ] { enable = false; } config;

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
      LOADED_FILE = loadedFile;
    };
    text = builtins.readFile ../pf-allowlist/pf.sh + builtins.readFile ./egress-load.sh;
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
      SUDO = "/usr/bin/sudo";
      NC = "/usr/bin/nc";
      DIG = "/usr/bin/dig";
      SSHD = "/usr/sbin/sshd";
      CRONTAB = "/usr/bin/crontab";
      AT = "/usr/bin/at";
      NIX = "/nix/var/nix/profiles/default/bin/nix";
      DSEDITGROUP = "/usr/sbin/dseditgroup";
    };
    text = builtins.readFile ./check.sh;
  };
in
{
  options.my.agentAccount.enable = lib.mkEnableOption "an account without administrator rights whose outgoing network is limited to loopback";

  config = lib.mkIf cfg.enable {
    assertions = [{
      assertion = lib.attrByPath [ "my" "headless" "privateHome" ] false config;
      message = "my.agentAccount needs my.headless.privateHome: its account must not read the primary user's home.";
    }];

    # A group of its own: homes of other accounts are open to `staff`.
    users.knownGroups = [ name ];
    users.groups.${name}.gid = uid;
    users.knownUsers = [ name ];
    users.users.${name} = {
      inherit home uid;
      gid = uid;
      description = "Coding agent";
      createHome = true;
      shell = "/bin/zsh";
      isHidden = true;
    };

    environment.etc."ssh/sshd_config.d/111-${name}.conf".text = login.sshdConfig;
    environment.systemPackages = [ check ];

    launchd.daemons.agent-egress = {
      command = "${egressLoad}/bin/agent-egress-load";
      serviceConfig = {
        RunAtLoad = true;
        # Renews the marker that a login needs, and reloads the rule in case something dropped it.
        StartInterval = 60;
        StandardErrorPath = "/var/log/agent-egress.log";
      };
    };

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
