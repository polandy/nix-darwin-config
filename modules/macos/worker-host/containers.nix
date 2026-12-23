# Docker for the workers: a Colima VM as a boot daemon, without a login. See docs/user/ammi.md.
{ config, lib, pkgs, ... }:

let
  cfg = config.my.workerHost;
  inherit (cfg) containers;
  user = config.system.primaryUser;
  inherit (config.users.users.${user}) home;
  yaml = pkgs.formats.yaml { };

  logFile = "${home}/Library/Logs/colima.log";
  job = "system/${config.launchd.labelPrefix}.colima";
  plist = "/Library/LaunchDaemons/${config.launchd.labelPrefix}.colima.plist";
  colimaHome = "${home}/.colima";
  # Colima's name for its default instance; the plain `colima` and `docker` commands then need no options.
  profile = "default";
  anyPort = [ 1 65535 ];

  colimaConfig = yaml.generate "colima.yaml" {
    cpu = containers.cpus;
    memory = containers.memoryGb;
    disk = containers.diskGb;
    arch = "aarch64";
    runtime = "docker";
    vmType = "vz";
    mountType = "virtiofs";
    mounts = map (dir: { location = "${home}/${dir}"; writable = true; }) containers.mounts;
    portForwarder = "ssh";
    forwardAgent = false;
    # ~/.ssh/config belongs to home-manager.
    sshConfig = false;
    autoActivate = true;
    # Lima's Rosetta (below) handles amd64.
    binfmt = false;
  };

  # Lima puts this before Colima's own settings, which publish ports on every interface and drop Rosetta while macOS's oahd is not running.
  limaOverride = yaml.generate "lima-override.yaml" {
    portForwards = [
      # The VM's own DNS server.
      {
        guestIP = "0.0.0.0";
        guestIPMustBeZero = false;
        guestPort = 53;
        proto = "any";
        ignore = true;
      }
      {
        guestIP = "0.0.0.0";
        guestIPMustBeZero = true;
        guestPortRange = anyPort;
        hostIP = "127.0.0.1";
        hostPortRange = anyPort;
        proto = "any";
      }
    ];
    vmOpts.vz.rosetta = {
      enabled = true;
      binfmt = true;
    };
  };

  run = pkgs.writeShellApplication {
    name = "colima-run";
    # lima-full: the Lima that nixpkgs' colima runs.
    runtimeInputs = [ pkgs.colima pkgs.lima-full pkgs.coreutils pkgs.docker-client logRotate ];
    runtimeEnv = {
      COLIMA_HOME = colimaHome;
      LIMA_HOME = "${colimaHome}/_lima";
      INSTANCE = "colima";
      PROFILE = profile;
      COLIMA_CONFIG = "${colimaConfig}";
      LIMA_OVERRIDE = "${limaOverride}";
      MOUNTS = lib.concatMapStringsSep ":" (dir: "${home}/${dir}") containers.mounts;
      LOG_FILE = logFile;
      POLL_SECONDS = "20";
      MAX_MISSES = "4";
      PROBE_SECONDS = "10";
      START_SECONDS = "900";
      STOP_SECONDS = "60";
    };
    text = builtins.readFile ./colima-run.sh;
  };

  prune = pkgs.writeShellApplication {
    name = "colima-prune";
    runtimeInputs = [ pkgs.colima pkgs.coreutils pkgs.docker-client ];
    runtimeEnv = {
      COLIMA_HOME = colimaHome;
      PROFILE = profile;
      KEEP_HOURS = toString (containers.pruneAfterDays * 24);
    };
    text = builtins.readFile ./colima-prune.sh;
  };

  logRotate = pkgs.writeShellApplication {
    name = "log-rotate";
    runtimeInputs = [ pkgs.coreutils pkgs.gzip ];
    runtimeEnv = {
      MAX_BYTES = toString (5 * 1024 * 1024);
      KEEP = "3";
    };
    text = builtins.readFile ../log-rotate.sh;
  };
in
{
  options.my.workerHost.containers = {
    enable = lib.mkEnableOption "Docker for the workers, in a Colima VM that starts at boot";

    cpus = lib.mkOption {
      type = lib.types.ints.positive;
      default = 6;
      description = "CPUs of the VM.";
    };
    memoryGb = lib.mkOption {
      type = lib.types.ints.positive;
      default = 8;
      description = "Memory of the VM. It takes all of it with use and gives none back before it restarts.";
    };
    diskGb = lib.mkOption {
      type = lib.types.ints.positive;
      default = 80;
      description = "Size of the sparse disk for images, containers and volumes. It can grow, never shrink.";
    };
    mounts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "dev" ".worktrees" ];
      description = "Directories below the home directory that containers can mount, writable. Nothing else of the Mac is visible in the VM.";
    };
    pruneAfterDays = lib.mkOption {
      type = lib.types.ints.positive;
      default = 7;
      description = "The weekly prune removes unused images and build cache older than this, never volumes.";
    };
  };

  config = lib.mkIf (cfg.enable && containers.enable) {
    # nixpkgs' docker-client brings compose and buildx and finds them without ~/.docker.
    environment.systemPackages = [ pkgs.colima pkgs.docker-client prune ];

    # For projects that mount a cache or temporary directory, which are outside the mounts otherwise.
    home-manager.users.${user} = { lib, ... }: {
      home.activation.containerDirs = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        run mkdir -p "$HOME/dev/.cache" "$HOME/dev/.tmp"
      '';
    };

    launchd.daemons.colima = {
      command = "${run}/bin/colima-run";
      serviceConfig = {
        UserName = user;
        RunAtLoad = true;
        KeepAlive = true;
        ThrottleInterval = 30;
        # Colima exits without it; not left to launchd.
        EnvironmentVariables.HOME = home;
        # Longer than a stop, the forced one included (STOP_SECONDS twice).
        ExitTimeOut = 150;
        # Without it launchd throttles the VM's CPU and disk.
        ProcessType = "Interactive";
        StandardOutPath = logFile;
        StandardErrorPath = logFile;
      };
    };

    launchd.daemons.colima-prune = {
      command = "${prune}/bin/colima-prune";
      serviceConfig = {
        UserName = user;
        EnvironmentVariables.HOME = home;
        StartCalendarInterval = [{ Weekday = 0; Hour = 4; Minute = 30; }];
        StandardOutPath = logFile;
        StandardErrorPath = logFile;
      };
    };

    # launchctl may load the changed job while the old one still stops its VM, and fail.
    system.activationScripts.postActivation.text = ''
      loaded=
      for _ in $(/usr/bin/seq 90); do
        if /bin/launchctl print ${job} 2>/dev/null | /usr/bin/grep -qF ${run}; then
          loaded=1
          break
        fi
        /bin/launchctl bootstrap system ${plist} 2>/dev/null || /bin/sleep 2
      done
      [ -n "$loaded" ] || echo "colima: not loaded; sudo launchctl bootstrap system ${plist}" >&2
    '';

    my.workerHost.checkEnv = {
      DOCKER_SIZE = "${toString containers.cpus} CPUs, ${toString containers.memoryGb} GB memory, ${toString containers.diskGb} GB disk";
      DOCKER_JOB = job;
      DOCKER_LOG = logFile;
    };
  };
}
