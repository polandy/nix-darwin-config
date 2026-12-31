{ config, lib, ... }:

let
  cfg = config.llm;
  # Arch ships ollama.service; defining it in systemd.services would replace it, so only drop-ins.
  dropIn = name: text: {
    "systemd/system/ollama.service.d/${name}.conf".text = "[Service]\n" + text;
  };
in
{
  config = lib.mkIf cfg.enable {
    # Wins CPU against e2e test containers (Docker: --cgroup-parent e2e.slice).
    systemd.slices.llm = {
      description = "Local LLM (ollama, bench, pilot)";
      sliceConfig.CPUWeight = 200;
    };
    systemd.slices.e2e = {
      description = "E2E test containers";
      sliceConfig.CPUWeight = 50;
    };

    environment.etc =
      # 0.0.0.0 for the hosts in the firewall.nix allow files; 127.0.0.1 once none is left.
      dropIn "override" ''
        Environment="OLLAMA_HOST=0.0.0.0:${toString cfg.ports.ollama}"
      ''
      // dropIn "llm-tuning" ''
        Environment=OLLAMA_FLASH_ATTENTION=1
        Environment=OLLAMA_KV_CACHE_TYPE=q8_0
        Environment=OLLAMA_NUM_PARALLEL=1
        Environment=OLLAMA_NO_CLOUD=1
      ''
      # Takes effect on the next ollama restart.
      // dropIn "llm-slice" ''
        Slice=llm.slice
      '';
  };
}
