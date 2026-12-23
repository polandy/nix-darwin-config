# Hardened Claude Code settings for unattended use, see docs/dev/ai-server.md.
{ config, lib, pkgs, ... }:

let
  guardBash = pkgs.writeShellApplication {
    name = "claude-guard-bash";
    runtimeInputs = [ pkgs.jq pkgs.gnugrep ];
    text = builtins.readFile ./guard-bash.sh;
  };
in
{
  options.my.claudeCode.askBeforeChanges = lib.mkOption {
    type = lib.types.bool;
    default = true;
    description = "Ask before file edits, git commit and git push; rm and mv are always asked.";
  };

  config.programs.claude-code = {
    enable = true;
    # Installed outside Nix (Homebrew cask on macOS, metapac on Linux).
    package = null;
    # Merge into ~/.claude/settings.json instead of a read-only symlink.
    mutableSettings = true;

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
        ] ++ [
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
          "Read(~/.ssh/**)"
          "Read(~/.aws/**)"
          "Read(~/.gnupg/**)"
          "Read(~/.config/sops/**)"
          "Edit(~/.claude/settings.json)"
          # Project settings take precedence and can set disableAllHooks.
          "Edit(//**/.claude/settings.json)"
          "Edit(//**/.claude/settings.local.json)"
        ];
      };

      hooks.PreToolUse = [{
        matcher = "Bash";
        hooks = [{
          type = "command";
          command = "${guardBash}/bin/claude-guard-bash";
        }];
      }];
    };
  };
}
