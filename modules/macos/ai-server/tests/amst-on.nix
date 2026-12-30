# amst with the parked my.aiServer on instead of Ollama, so CI keeps the module evaluating (needs --impure).
((builtins.getFlake (toString ../../../..)).darwinConfigurations.amst.extendModules {
  modules = [
    ({ lib, ... }: {
      my.ollama.enable = lib.mkForce false;
      my.headless.gpuWiredLimitMb = lib.mkForce 212992;
      my.aiServer = {
        enable = lib.mkForce true;
        gpuWiredLimitMb = 212992;
        model = "example/model";
      };
    })
  ];
}).config
