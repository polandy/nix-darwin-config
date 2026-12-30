# Daily job that empties an account's Go build cache above a limit. See docs/user/ammi.md.
# Daemons, not agents: fanind's account never logs in. Independent of my.workerHost.enable, the cache stays when workers are off.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.workerHost.goCacheLimit;
  inherit (config.my.workerHost) fanind;
  accounts = [ config.system.primaryUser ] ++ lib.optional fanind.enable fanind.user;

  package = pkgs.writeShellApplication {
    name = "go-cache-limit";
    # go: GOCACHE's default does not depend on the version, and mise's may not be installed yet.
    runtimeInputs = [ pkgs.coreutils pkgs.go ];
    runtimeEnv = {
      LIMIT_GB = toString cfg.limitGb;
      PGREP = "/usr/bin/pgrep";
    };
    text = builtins.readFile ./go-cache-limit.sh;
  };

  daemon = account:
    let
      home = "/Users/${account}";
      log = "${home}/Library/Logs/go-cache-limit.log";
    in
    lib.nameValuePair "go-cache-limit-${account}" {
      command = "${package}/bin/go-cache-limit";
      serviceConfig = {
        UserName = account;
        EnvironmentVariables.HOME = home;
        StartCalendarInterval = [{ Hour = 4; Minute = 0; }];
        StandardOutPath = log;
        StandardErrorPath = log;
      };
    };
in
{
  options.my.workerHost.goCacheLimit = {
    enable = lib.mkEnableOption "a daily job that empties a Go build cache above a size limit";
    limitGb = lib.mkOption {
      type = lib.types.ints.positive;
      default = 60;
      description = "Size of an account's Go build cache in GiB above which the job runs `go clean -cache`.";
    };
  };

  config = lib.mkIf cfg.enable {
    environment.systemPackages = [ package ];
    launchd.daemons = lib.listToAttrs (map daemon accounts);
  };
}
