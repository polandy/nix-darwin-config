{ config, lib, pkgs, ... }:

let
  cfg = config.llm;
  opencode = import ./opencode.nix { inherit cfg lib pkgs; };
  inherit (import ./sockets.nix { inherit cfg pkgs; }) openrouterSocket;

  # Reviewed ai-sandbox scripts: only @placeholders@ are filled; host tools stay called by name.
  vars = {
    inherit (cfg) agentUser agentHome agentDir ownerUser binDir socketDir sandboxNetDir;
    inherit openrouterSocket;
    openrouterPort = toString cfg.ports.openrouter;
    proxyPort = toString cfg.ports.proxy;
    ollamaPort = toString cfg.ports.ollama;
    defaultModel = cfg.models.cloud.id;
    modelCase = lib.concatMapStringsSep "|" (m: m.id) (lib.attrValues cfg.models);
    repoCase = lib.concatStringsSep "|" cfg.sandbox.repos;
    repos = lib.concatStringsSep " " cfg.sandbox.repos;
    opencode = "${opencode.config}";
    opencodeMount = opencode.mount;
    opencodePublic = "${opencode.public}";
    publicRepos = lib.concatStringsSep " " cfg.sandbox.publicRepos;
    ocConfig = "${oc-config}/bin/oc-config";
    jq = "${pkgs.jq}/bin/jq";
    repoProfiles = "${opencode.repos}";
    inner = "${inner}/bin/inner";
    herdrFilter = "${herdr-filter}/bin/herdr-filter";
  };
  fill = text: builtins.replaceStrings (map (n: "@${n}@") (lib.attrNames vars)) (lib.attrValues vars) text;

  tool = name: checkPhase: pkgs.writeTextFile {
    inherit name checkPhase;
    executable = true;
    destination = "/bin/${name}";
    text = fill (builtins.readFile ./sandbox/${name});
  };
  shellCheck = name: ''
    if grep -n '@[A-Za-z]*@' "$target"; then echo "unfilled placeholder in ${name}"; exit 1; fi
    ${pkgs.shellcheck}/bin/shellcheck --rcfile ${./sandbox/.shellcheckrc} -S warning "$target"
  '';
  shell = name: tool name (shellCheck name);

  inner = tool "inner" ''
    ${shellCheck "inner"}
    PATH=${lib.makeBinPath [ pkgs.bash pkgs.coreutils pkgs.curl pkgs.socat ]}:$PATH \
      ${pkgs.python3}/bin/python3 ${./tests/oc-openrouter.py} ${config.systemd.services.oc-openrouter.serviceConfig.ExecStart} "$target" \
      ${config.systemd.services.oc-openrouter.serviceConfig.Type or "simple"}
  '';
  oc-config = tool "oc-config" ''
    ${shellCheck "oc-config"}
    PATH=${pkgs.jq}/bin:$PATH ${pkgs.bash}/bin/bash ${./tests/oc-config.sh} "$target" ${lib.escapeShellArg vars.publicRepos}
  '';
  herdr-filter = tool "herdr-filter" ''
    ${pkgs.python3}/bin/python3 -I -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' "$target"
  '';
  oc-shot = tool "oc-shot" ''
    ${pkgs.nodejs}/bin/node --check "$target"
  '';

  # Linked into binDir: sudoers (host-local) and the sandbox call them by name.
  linked = {
    oc-sandbox = tool "oc-sandbox" ''
      ${shellCheck "oc-sandbox"}
      PATH=${lib.makeBinPath [ pkgs.bash pkgs.jq pkgs.python3 ]}:$PATH bash ${./tests/oc-sandbox-key.sh} "$target" ${cfg.sandbox.keyFile}
    '';
    oc = shell "oc";
    oc-net = tool "oc-net" ''
      ${shellCheck "oc-net"}
      PATH=${lib.makeBinPath [ pkgs.bash pkgs.curl pkgs.tinyproxy ]}:$PATH bash ${./tests/oc-net.sh} "$target" \
        ${pkgs.writeText "base.filter" config.environment.etc."${lib.removePrefix "/etc/" cfg.sandboxNetDir}/base.filter".text}
    '';
    oc-preview = shell "oc-preview";
    oc-outbox = shell "oc-outbox";
    inherit oc-shot;
  };
in
{
  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = lib.mapAttrsToList (n: p: "L+ ${cfg.binDir}/${n} - - - - ${p}/bin/${n}") linked;
  };
}
