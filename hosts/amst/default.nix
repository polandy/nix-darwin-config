{ home-manager, pkgs, ... }:

# Mac Studio (256 GB), run headless as the local LLM server (Ollama), like ammi.
{
  imports = [
    ../../modules/macos
    ../../modules/macos/headless
    ../../modules/macos/ollama
    ../../modules/macos/node-exporter
    ../../modules/macos/ai-server
    ../../modules/home-manager
    home-manager.darwinModules.home-manager
  ];

  # Must match the flake config name (`just switch` uses hostname -s)
  networking.hostName = "amst";
  networking.localHostName = "amst";
  networking.computerName = "amst";

  my.headless = {
    enable = true;
    privateHome = true;
    screenSharing.enable = true;
    # 208 GiB for the GPU, 48 GiB for macOS; the sum is in docs/dev/ai-server.md.
    gpuWiredLimitMb = 212992;
    # Reached over the LAN, no Tailscale.
    ssh.authorizedKeys = import ../../modules/macos/headless/authorized-keys.nix;
  };

  my.ollama = {
    enable = true;
    host = "0.0.0.0";
    # Host-local since this repo is public; written by bootstrap.sh.
    allowedClientsFile = "/etc/ollama/allowed-clients";
    contextLength = 65536;
    keepAlive = "-1";
    # Chat model plus embeddinggemma.
    maxLoadedModels = 2;
    # A background job does not block a chat.
    numParallel = 2;
    kvCacheType = "q8_0";
    defaultModel = "gemma4:26b-mlx";
    environment.OLLAMA_KV_CACHE_POLICY = "lean";
    memoryWatch = {
      enable = true;
      # Room for two long conversations, still a bound for the engine planned beside it.
      maxFootprintMb = 40960;
    };
  };

  my.nodeExporter.enable = true;

  # Parked: docs/dev/ai-server.md.
  my.aiServer.enable = false;

  # herdr CLI and herdr-core (hc), as on ammi.
  homebrew.brews = [ "herdr" ];
  environment.systemPackages = [ (pkgs.callPackage ../../pkgs/herdr-core.nix { }) ];

  home-manager.users.andy = import ./home.nix;
}
