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
    screenSharing.enable = true;
    # 32 GB: 24 GB for the GPU (LLMs), ~8 GB left for macOS and services.
    gpuWiredLimitMb = 24576;
    # Reached over the LAN (from outside through WireGuard), no Tailscale.
    ssh.authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILZSN0OOhw0ZZXb3ZYHjlZmKk1ep8v1aaHRBPNfKtqTp andy@nuc"
    ];
  };

  # Paperless runs on another host and calls the API over the LAN.
  my.ollama = {
    enable = true;
    host = "0.0.0.0";
  };

  # herdr CLI and server, so agents on other hosts can spawn workers here.
  homebrew.brews = [ "herdr" ];

  home-manager.users.andy = import ./home.nix;
}
