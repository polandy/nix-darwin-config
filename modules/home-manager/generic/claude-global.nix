# Global ~/.claude/CLAUDE.md for Claude Code on every host (the claude-code module is only on amst and ammi).
{ ... }:

{
  home.file.".claude/CLAUDE.md".text = ''
    # Git worktrees

    - Never create worktrees beside a checkout or anywhere else in the home directory.
    - Put them under `~/.worktrees/<repo>/<branch>`, with `/` in the branch name replaced by `-`
      (e.g. `git worktree add ~/.worktrees/nix-darwin-config/feat-foo -b feat/foo origin/main`).
    - Remove a worktree as soon as its task is done (PR merged or closed, or work abandoned):
      `git worktree remove <path>`, delete the local branch, and remove empty `~/.worktrees/<repo>` folders.
  '';
}
