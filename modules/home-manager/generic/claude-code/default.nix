# Hardened Claude Code settings for unattended use, see docs/dev/ai-server.md.
{ config, lib, pkgs, ... }:

let
  guardBash = pkgs.writeShellApplication {
    name = "claude-guard-bash";
    runtimeInputs = [ pkgs.coreutils pkgs.findutils pkgs.jq pkgs.gnugrep ];
    text = builtins.readFile ./guard-bash.sh;
  };
in
{
  options.my.claudeCode.askBeforeChanges = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = ''
      Ask before file edits, git commit, git push and every rm and mv. When
      false, the guard hook alone decides about rm and mv: it asks unless every
      path is below ~/dev/worktrees.
    '';
  };

  # enable, package and mutableSettings come from ../claude-global.nix.
  config.programs.claude-code = {
    settings = {
      permissions = {
        allow = [
          "Read"
          "Glob"
          "Grep"
          "Bash(git status:*)"
          "Bash(git diff:*)"
          "Bash(git log:*)"
          "Bash(git show:*)"
          "Bash(ls:*)"
        ];
        ask = lib.optionals config.my.claudeCode.askBeforeChanges [
          "Edit"
          "Write"
          "Bash(git commit:*)"
          "Bash(git push:*)"
          # An ask rule wins over the hook's "allow".
          "Bash(rm:*)"
          "Bash(mv:*)"
        ];
        deny = [
          "Bash(sudo:*)"
          "Bash(/usr/bin/sudo:*)"
          "Bash(su:*)"
          "Bash(chmod:*)"
          "Bash(chown:*)"
          "Bash(sysctl:*)"
          "Bash(launchctl:*)"
          "Bash(pmset:*)"
          "Bash(diskutil:*)"
          "Bash(rm -rf:*)"
          "Bash(git push --force:*)"
          "Bash(git push -f:*)"
          "Bash(git reset --hard:*)"
          "Bash(curl:*)"
          "Bash(/usr/bin/curl:*)"
          "Bash(wget:*)"
          "Read(**/.env)"
          "Read(**/.env.*)"
          "Read(**/*.pem)"
          "Read(~/.aws/**)"
          "Read(~/.gnupg/**)"
          "Edit(~/.claude/settings.json)"
          # Project settings take precedence and can set disableAllHooks.
          "Edit(//**/.claude/settings.json)"
          "Edit(//**/.claude/settings.local.json)"
          # From ../claude-read-denials.nix.
        ] ++ config.my.claudeCode.readDenials;
      };

      hooks.PreToolUse = [{
        matcher = "Bash";
        hooks = [{
          type = "command";
          command = "${guardBash}/bin/claude-guard-bash";
          # A hook that cannot start or times out would let the command through.
          onFailure = "block";
        }];
      }];
    };
  };
}
