# Claude Code on every host: no attribution, global CLAUDE.md (docs/dev/ai-server.md).
{ ... }:

{
  programs.claude-code = {
    enable = true;
    # Installed outside Nix (Homebrew cask on macOS, metapac on Linux).
    package = null;
    # Merge into ~/.claude/settings.json instead of a read-only symlink.
    mutableSettings = true;
    # Object form: older versions reject attribution = false and skip the whole file.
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
