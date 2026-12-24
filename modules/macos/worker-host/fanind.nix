# An account without administrator rights in which fanind, on another host, runs workers over SSH. See docs/user/ammi.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.workerHost;
  inherit (cfg) fanind;
  tunnel = "127.0.0.1:${toString fanind.tunnelPort}";

  authorizedKeys = pkgs.writeShellApplication {
    name = "worker-authorized-keys";
    runtimeInputs = [ pkgs.coreutils ];
    runtimeEnv = {
      CLIENTS_FILE = fanind.allowedClientsFile;
      TUNNEL = tunnel;
      PUBLIC_KEY = fanind.publicKey;
    };
    text = builtins.readFile ../pf-allowlist/clients.sh + builtins.readFile ./authorized-keys.sh;
  };
in
{
  options.my.workerHost.fanind = {
    enable = lib.mkEnableOption "an account in which fanind runs workers over SSH";

    user = lib.mkOption {
      type = lib.types.str;
      default = "worker";
      description = "Name of the account.";
    };
    uid = lib.mkOption {
      type = lib.types.ints.between 501 899;
      default = 550;
      description = "Its uid; must be free before the switch that creates the account.";
    };
    publicKey = lib.mkOption {
      type = lib.types.str;
      description = "fanind's public key, the only way into the account.";
    };
    tunnelPort = lib.mkOption {
      type = lib.types.port;
      default = 7421;
      description = "The loopback port on which fanind may offer its API here, through a reverse tunnel.";
    };
    allowedClientsFile = lib.mkOption {
      type = lib.types.str;
      default = "/etc/worker-host/allowed-clients";
      description = ''
        Host-local file with the IPv4 addresses or CIDRs fanind may come from, one
        per line, # starts a comment. Without a valid one the key does not work.
      '';
    };
  };

  config = lib.mkIf (cfg.enable && fanind.enable) {
    assertions = [{
      assertion = lib.attrByPath [ "my" "headless" "privateHome" ] false config;
      message = "my.workerHost.fanind needs my.headless.privateHome: its account must not read the primary user's home.";
    }];

    users.knownUsers = [ fanind.user ];
    users.users.${fanind.user} = {
      inherit (fanind) uid;
      description = "fanind workers";
      home = "/Users/${fanind.user}";
      createHome = true;
      shell = "/bin/zsh";
      isHidden = true;
    };

    # Homebrew's completions belong to the primary user, so compinit stops there with a question ("insecure directories").
    # Home Manager's zshrc runs compinit in both accounts; here it leaves such directories out without asking.
    programs.zsh.enableGlobalCompInit = false;
    home-manager.users.${fanind.user}.programs.zsh.completionInit = "autoload -U compinit && compinit -i";

    environment.etc."ssh/sshd_config.d/110-${fanind.user}.conf".text = ''
      Match User ${fanind.user}
        AllowUsers ${fanind.user}
        AuthenticationMethods publickey
        AuthorizedKeysFile none
        # sshd refuses a program below the group-writable /nix/store.
        AuthorizedKeysCommand /bin/bash ${authorizedKeys}/bin/worker-authorized-keys
        AuthorizedKeysCommandUser _sshd
        # The key's port-forwarding option alone would allow -L and sockets too.
        AllowTcpForwarding remote
        AllowStreamLocalForwarding no
        PermitListen ${tunnel}
    '';

    my.workerHost.checkEnv = {
      FANIND_USER = fanind.user;
      FANIND_UID = toString fanind.uid;
      FANIND_KEYS = "${authorizedKeys}/bin/worker-authorized-keys";
      FANIND_CLIENTS = fanind.allowedClientsFile;
      DSEDITGROUP = "/usr/sbin/dseditgroup";
    };
  };
}
