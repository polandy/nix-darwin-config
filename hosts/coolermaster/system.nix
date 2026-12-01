{ ... }:

{
  imports = [
    ../../modules/system-manager
    ../../modules/system-manager/llm
    ../../modules/system-manager/fanind.nix
    ../../modules/system-manager/sunshine.nix
  ];

  fanind.enable = true;
  sunshine.enable = true;

  llm = {
    enable = true;
    # Created by hand, owned by the agent user, mode 0400; never read by Nix.
    sandbox.keyFile = "/home/aiagent/.openrouter-apikey";
  };

  environment.etc."sddm.conf.d/autologin.conf".text = ''
    [Autologin]
    User=andy
    Session=hyprland
  '';

  # Home DNS server via host-local dns-local.conf (docs/user/coolermaster-host-local-files.md).
}
