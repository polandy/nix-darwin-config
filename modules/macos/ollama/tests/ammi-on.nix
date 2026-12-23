# ammi's configuration with Ollama switched on, so CI checks the way back while hosts/ammi has it off (needs --impure).
((builtins.getFlake (toString ../../../..)).darwinConfigurations.ammi.extendModules {
  modules = [ ({ lib, ... }: { my.ollama.enable = lib.mkForce true; }) ];
}).config
