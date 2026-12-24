# Claude Code on every host: no file tool reads credentials or browser profiles. Limits: docs/dev/ai-server.md.
{ config, lib, pkgs, ... }:

let
  denials = config.my.claudeCode.readDenials;
in
{
  options.my.claudeCode.readDenials = lib.mkOption {
    type = lib.types.listOf lib.types.str;
    readOnly = true;
    description = "Read rules added to permissions.deny in ~/.claude/settings.json.";
    default = [
      "Read(~/.ssh/**)"
      "Read(~/.config/sops/**)"
      "Read(~/.config/gh/**)"
      # Its YAML files stay readable, they name secrets and hold none.
      "Read(~/.config/fanin/**/*.env*)"
      "Read(~/.config/fanin/**/*token*)"
      "Read(~/.config/fanin/**/*secret*)"
      # Holds the run token.
      "Read(~/.config/fanin/**/mcp.json)"
    ] ++ map (dir: "Read(~/${dir}/**)") [
      ".mozilla"
      ".config/mozilla"
      ".config/chromium"
      ".config/google-chrome"
      ".config/BraveSoftware"
      "Library/Application Support/Firefox"
      "Library/Application Support/Chromium"
      "Library/Application Support/Google"
      "Library/Application Support/BraveSoftware"
      "Library/Safari"
      "Library/Containers/com.apple.Safari"
      "Library/Cookies"
    ];
  };

  # programs.claude-code.settings would replace the whole deny list, and with it the rules a dev machine has of its own.
  config.home.activation.claudeCodeReadDenials = lib.hm.dag.entryAfter [ "claudeCodeSettings" ] (
    lib.hm.generators.mkImpureConfigMerger {
      inherit pkgs;
      path = "${config.programs.claude-code.configDir}/settings.json";
      staticSettings = (pkgs.formats.json { }).generate "claude-code-read-denials.json" { deny = denials; };
      jqOperation = ''
        ($dynamic.permissions.deny // []) as $own
        | $dynamic * {permissions: {deny: ($own + ($static.deny - $own))}}
      '';
      format = "json";
      empty = "{}";
      mode = "600";
    }
  );
}
