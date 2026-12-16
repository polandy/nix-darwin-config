{ home-manager, ... }:

# Mac mini (M2 Pro, 32 GB), run headless as a LAN server for local LLMs (Ollama).
{
  imports = [
    ../../modules/macos
    ../../modules/macos/headless
    ../../modules/macos/ollama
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
    ssh.authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILZSN0OOhw0ZZXb3ZYHjlZmKk1ep8v1aaHRBPNfKtqTp andy@nuc"
    ];
  };

  # Paperless and Open WebUI run on the nuc and call the API over the LAN.
  my.ollama = {
    enable = true;
    host = "0.0.0.0";
    # The nuc's address, host-local since this repo is public (docs/user/ammi.md).
    allowedClientsFile = "/etc/ollama/allowed-clients";
    # opencode's window (home.nix); MLX sizes its parallelism from it.
    contextLength = 65536;
    keepAlive = "1h";
    # The chat model plus a small one (embeddinggemma for Paperless), so an embedding
    # call no longer evicts it; two ~17 GB models still do not fit and evict each other.
    maxLoadedModels = 2;
    # Per model: one coding session; more would multiply a GGUF model's 64k KV cache.
    numParallel = 1;
    kvCacheType = "q8_0";
    defaultModel = "qwen3.8:27b-mlx";
  };

  # herdr CLI and server, so agents on other hosts can spawn workers here.
  homebrew.brews = [ "herdr" ];

  home-manager.users.andy = import ./home.nix;
}
