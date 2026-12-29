# ammi as a worker host (docs/user/ammi.md, "Back to workers"), so CI checks that state whatever hosts/ammi has on (needs --impure).
((builtins.getFlake (toString ../../../..)).darwinConfigurations.ammi.extendModules {
  modules = [
    ({ lib, ... }: {
      my.ollama.enable = lib.mkForce false;
      my.workerHost.maxWorkers = lib.mkForce 5;
      my.workerHost.containers.enable = lib.mkForce true;
    })
  ];
}).config
