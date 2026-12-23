# Global Claude Code settings and ~/.claude/CLAUDE.md on every host
# (the hardened claude-code module is only on amst and ammi).
{ ... }:

{
  programs.claude-code = {
    enable = true;
    # Installed outside Nix (Homebrew cask on macOS, metapac on Linux).
    package = null;
    # Merge into ~/.claude/settings.json instead of a read-only symlink.
    mutableSettings = true;
    # No Co-Authored-By, PR footer or Claude-Session trailer. The object form, not
    # attribution = false: older versions reject that and skip the whole settings file.
    settings.attribution = {
      commit = "";
      pr = "";
      sessionUrl = false;
    };
  };

  home.file.".claude/CLAUDE.md".text = ''
    # Git worktrees

    - Never create worktrees beside a checkout or anywhere else in the home directory.
    - Put them under `~/.worktrees/<repo>/<branch>`, with `/` in the branch name replaced by `-`
      (e.g. `git worktree add ~/.worktrees/nix-darwin-config/feat-foo -b feat/foo origin/main`).
    - Remove a worktree as soon as its task is done (PR merged or closed, or work abandoned):
      `git worktree remove <path>`, delete the local branch, and remove empty `~/.worktrees/<repo>` folders.
  '';
}
