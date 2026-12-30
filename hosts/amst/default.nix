{ home-manager, pkgs, ... }:

# Mac Studio (256 GB), run headless as the local server for LLMs (Ollama, like ammi) and images (ComfyUI).
{
  imports = [
    ../../modules/macos
    ../../modules/macos/headless
    ../../modules/macos/ollama
    ../../modules/macos/comfyui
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

  my.comfyui = {
    enable = true;
    # The same clients as Ollama's.
    allowedClientsFile = "/etc/ollama/allowed-clients";
    # Z-Image-Turbo (Apache-2.0).
    models =
      let
        base = "https://huggingface.co/Comfy-Org/z_image_turbo/resolve/6fc90a3b1b653e935a0d175e260736de25b84df5/split_files";
      in
      [
        {
          url = "${base}/diffusion_models/z_image_turbo_bf16.safetensors";
          sha256 = "2407613050b809ffdff18a4ac99af83ea6b95443ecebdf80e064a79c825574a6";
          folder = "diffusion_models";
        }
        {
          url = "${base}/text_encoders/qwen_3_4b.safetensors";
          sha256 = "6c671498573ac2f7a5501502ccce8d2b08ea6ca2f661c458e708f36b36edfc5a";
          folder = "text_encoders";
        }
        {
          url = "${base}/vae/ae.safetensors";
          sha256 = "afc8e28272cd15db3919bacdb6918ce9c1ed22e96cb12c4d5ed0fba823529e38";
          folder = "vae";
        }
      ];
  };

  my.nodeExporter.enable = true;

  # Parked: docs/dev/ai-server.md.
  my.aiServer.enable = false;

  # herdr CLI and herdr-core (hc), as on ammi.
  homebrew.brews = [ "herdr" ];
  environment.systemPackages = [ (pkgs.callPackage ../../pkgs/herdr-core.nix { }) ];

  home-manager.users.andy = import ./home.nix;
}
