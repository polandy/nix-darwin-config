# ammi with web research on (docs/user/ammi.md, "Web research"), so CI tests the service although hosts/ammi has it off (needs --impure).
((builtins.getFlake (toString ../../../..)).darwinConfigurations.ammi.extendModules {
  modules = [ ({ lib, ... }: { my.agentAccount.research.enable = lib.mkForce true; }) ];
}).config
