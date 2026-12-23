# ammi with Ollama on as documented (docs/user/ammi.md: no Docker VM, one worker), so CI checks the way back while hosts/ammi has it off (needs --impure).
((builtins.getFlake (toString ../../../..)).darwinConfigurations.ammi.extendModules {
  modules = [
    ({ lib, ... }: {
      my.ollama.enable = lib.mkForce true;
      my.workerHost.maxWorkers = lib.mkForce 1;
      my.workerHost.containers.enable = lib.mkForce false;
    })
  ];
}).config
