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
    # 224 GiB for the GPU, 32 GiB for macOS; the sum is in docs/dev/ai-server.md.
    gpuWiredLimitMb = 229376;
    # Reached over the LAN, no Tailscale.
    ssh.authorizedKeys = import ../../modules/macos/headless/authorized-keys.nix;
  };

  my.ollama = {
    enable = true;
    host = "0.0.0.0";
    # Host-local since this repo is public; written by bootstrap.sh.
    allowedClientsFile = "/etc/ollama/allowed-clients";
    contextLength = 65536;
    # Frees the GPU memory of idle models; loading one again takes seconds, its prompt cache is lost.
    keepAlive = "1h";
    # Coding model, review model, chat model and embeddinggemma; with fewer, an embedding call evicts one.
    maxLoadedModels = 4;
    # A background job does not block a chat.
    numParallel = 2;
    kvCacheType = "q8_0";
    defaultModel = "gemma4:26b-mlx";
    environment.OLLAMA_KV_CACHE_POLICY = "lean";
    memoryWatch = {
      enable = true;
      # Room for two long conversations, still a bound for the models beside it.
      maxFootprintMb = 40960;
    };
    metrics.enable = true;
  };

  my.comfyui = {
    enable = true;
    # The same clients as Ollama's.
    allowedClientsFile = "/etc/ollama/allowed-clients";
    # Z-Image-Turbo and FLUX.2 klein 4B share the text encoder. Licences: docs/dev/ai-server.md.
    models =
      let
        zImage = "https://huggingface.co/Comfy-Org/z_image_turbo/resolve/6fc90a3b1b653e935a0d175e260736de25b84df5/split_files";
        klein = "https://huggingface.co/black-forest-labs/FLUX.2-klein-4B/resolve/e7b7dc27f91deacad38e78976d1f2b499d76a294";
        flux2 = "https://huggingface.co/Comfy-Org/flux2-dev/resolve/9630c1b4b6e690497ae0c19bb6b1b35d4ebedcb7/split_files";
      in
      [
        {
          url = "${zImage}/diffusion_models/z_image_turbo_bf16.safetensors";
          sha256 = "2407613050b809ffdff18a4ac99af83ea6b95443ecebdf80e064a79c825574a6";
          folder = "diffusion_models";
        }
        {
          url = "${zImage}/text_encoders/qwen_3_4b.safetensors";
          sha256 = "6c671498573ac2f7a5501502ccce8d2b08ea6ca2f661c458e708f36b36edfc5a";
          folder = "text_encoders";
        }
        {
          url = "${zImage}/vae/ae.safetensors";
          sha256 = "afc8e28272cd15db3919bacdb6918ce9c1ed22e96cb12c4d5ed0fba823529e38";
          folder = "vae";
        }
        {
          url = "${klein}/flux-2-klein-4b.safetensors";
          sha256 = "ec3d4e733a771f61c052fb4856c48b336c55eaf2c65487c2a1faeb9bbda7a343";
          folder = "diffusion_models";
        }
        {
          url = "${flux2}/vae/flux2-vae.safetensors";
          sha256 = "d64f3a68e1cc4f9f4e29b6e0da38a0204fe9a49f2d4053f0ec1fa1ca02f9c4b5";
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
