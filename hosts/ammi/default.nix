{ config, home-manager, lib, pkgs, ... }:

# Mac mini (M2 Pro, 32 GB), run headless as the local LLM server (Ollama), with one coding worker beside it.
{
  imports = [
    ../../modules/macos
    ../../modules/macos/headless
    ../../modules/macos/ollama
    ../../modules/macos/node-exporter
    ../../modules/macos/nxnative
    ../../modules/macos/worker-host
    ../../modules/macos/agent-account
    ../../modules/home-manager
    home-manager.darwinModules.home-manager
  ];

  # Must match the flake config name (`just switch` uses hostname -s)
  networking.hostName = "ammi";
  networking.localHostName = "ammi";
  networking.computerName = "ammi";

  my.headless = {
    enable = true;
    privateHome = true;
    screenSharing.enable = true;
    # 32 GB: 26 GB for the GPU (model + KV cache + MLX workspace), 6 GB for macOS.
    gpuWiredLimitMb = 26624;
    # Reached over the LAN (from outside through WireGuard), no Tailscale.
    ssh.authorizedKeys = import ../../modules/macos/headless/authorized-keys.nix;
  };

  # Paperless and Open WebUI run on the nuc and call the API over the LAN.
  my.ollama = {
    # On again since 2026-12-29, for a while; back to workers: docs/user/ammi.md.
    enable = true;
    host = "0.0.0.0";
    # The nuc's address, host-local since this repo is public (docs/user/ammi.md).
    allowedClientsFile = "/etc/ollama/allowed-clients";
    # opencode's window (home.nix); MLX sizes its parallelism from it.
    contextLength = 65536;
    # Never unload when idle: a reload costs ~10x on the first prompt; the scheduler still evicts when another model needs room.
    keepAlive = "-1";
    # Chat model plus embeddinggemma (Paperless); two ~17 GB models would evict each other.
    maxLoadedModels = 2;
    # Per model; more would multiply a GGUF model's 64k KV cache.
    numParallel = 1;
    kvCacheType = "q8_0";
    # qwen3.8:27b-mlx (dense) was too slow on the M2 Pro.
    defaultModel = "gemma4:26b-mlx";
    environment.OLLAMA_KV_CACHE_POLICY = "lean";
    # The MLX runner grows from 17 GB to over 40 GB with use; reloaded when idle above 24 GiB.
    memoryWatch.enable = true;
  };

  # Scraped by the Prometheus on the nuc (docs/user/ammi.md).
  my.nodeExporter.enable = true;

  # Trying out Switch games as native Mac apps; Ollama is stopped while playing (docs/user/nxnative.md).
  my.nxnative.enable = true;

  # Limits, memory plan and measurements in docs/user/ammi.md.
  my.workerHost = {
    enable = true;
    maxWorkers = 1;
    # Stays on when the workers are off: the cache stays behind.
    goCacheLimit.enable = true;
    # No room for the Docker VM beside the models.
    containers.enable = false;
    # More than the module's 6: ammi has 12 cores (8 performance, 4 efficiency).
    containers.cpus = 10;
    fanind = {
      enable = true;
      # Unique per worker host, fanind checks it; the default 7421 belongs to another host.
      tunnelPort = 7422;
      publicKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOwJDJP8LY5gUAh9QW438i8Gwfbk4D0CHTmKdY2Pl/+g fanind-worker-hosts";
    };
  };

  # Host-local files, the hosts it may reach and the check: docs/user/ammi.md.
  my.agentAccount = {
    enable = true;
    opencode.enable = true;
    # Off: the agent only writes code (docs/user/ammi.md, "Web research").
    research.enable = false;
    playwrightBrowsers = pkgs.callPackage ../../pkgs/playwright-browsers.nix { };
  };

  # herdr CLI and server, so agents on other hosts can spawn workers here.
  homebrew.brews = [ "herdr" ];
  # herdr-core (hc), so the nuc's hc and the herdr apps reach ammi as a machine (docs/user/ammi.md).
  environment.systemPackages = [ (pkgs.callPackage ../../pkgs/herdr-core.nix { }) ];

  home-manager.users.andy = import ./home.nix;
  # Unsigned: the account has no key of its own.
  home-manager.users.${config.my.workerHost.fanind.user} = lib.mkIf (config.my.workerHost.enable && config.my.workerHost.fanind.enable) {
    programs.git.settings.user = {
      name = "polandy";
      email = "code@pollari.ch";
    };
  };
}
