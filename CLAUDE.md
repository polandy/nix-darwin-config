# Workflow for workers

- Own git worktree under `~/.worktrees/nix-darwin-config/<branch>` (`/` → `-`; global rule in `modules/home-manager/generic/claude-global.nix`), removed once the PR is merged or closed; one task per PR; docs in the same PR (`docs/user/` or `docs/dev/` only).
- Local CI mirror before every push (see `.github/workflows/ci.yml`):
  - `nix run .#formatter.x86_64-linux -- --check .` (fix with `just fmt`)
  - `nix run nixpkgs#actionlint` and `nix run nixpkgs#zizmor -- .github` (workflow lint)
  - `just lint` (statix and deadnix; `statix.toml` disables the empty-pattern and repeated-keys style lints)
  - `nix eval --raw '.#<attr>.drvPath'` for each configuration the change affects; darwin attrs evaluate only on macOS.
- Never run `just switch` or any activation from a worker.
- Commits are Conventional Commits (feat|fix|docs|chore|refactor|test|ci) without attribution lines.
- Commits must be signed: the `main` ruleset rejects unsigned ones. Before pushing, check that `ssh-add -L` lists the signing key and that `git log --show-signature -1` shows a good signature; never push unsigned commits or disable `commit.gpgsign`.
- Never rebase or force-push a feature branch: `git merge origin/main` and push normally (squash merge keeps `main` linear).
- Review every PR with `/pr-review` (`.claude/skills/pr-review`); it runs in a fresh forked agent, never inline in the implementing session, and posts the `## PR quality review` comment the merge gate reads.
- Secrets only through sops-nix in `secrets/`; never commit plaintext.
