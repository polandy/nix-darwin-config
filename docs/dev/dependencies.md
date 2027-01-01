# Dependency updates

- **Flake inputs:** `update-flake-lock.yml` opens a weekly `chore(flake): update inputs` PR.
- **Held-back nixpkgs for system-manager:** `nixpkgs-system-manager` is pinned to a fixed rev in its URL, so the weekly `nix flake update` leaves it alone, and `system-manager` follows it instead of `nixpkgs`. Since a nixpkgs change between 2026-12-17 and 2026-12-31, the `userborn` module reads `security.loginDefs`, which system-manager does not declare, and `systemConfigs.x1` / `systemConfigs.coolermaster` fail to evaluate. Once they evaluate with `nixpkgs` again, point the follows back at `nixpkgs` and drop the pin.
- **GitHub Actions:** Dependabot (`.github/dependabot.yml`) opens one grouped weekly PR for minor and patch updates, with a 7-day cooldown. Every `uses:` is pinned to a commit hash with the tag as a trailing comment, which Dependabot keeps current.
- **Go module of `agent-proxy`** (`modules/macos/agent-account/proxy`): updated by hand, together with `vendorHash` in `modules/macos/agent-account/default.nix`. Dependabot does not change that hash, and auto-merge would land its PR with a build that fails, because the check `ammi` is not required.
- **Auto-merge:** `dependabot-automerge.yml` enables auto-merge (squash) on Dependabot PRs unless the update is a major one. It merges once the required checks are green.
- **Major updates:** Dependabot opens them as separate PRs that stay open; each becomes its own narrow task.
- **Workflow lint:** CI job `workflows` runs `actionlint` and `zizmor`; run both locally before pushing (see `CLAUDE.md`).
- **Nix lint:** CI job `nix-lint` runs `statix` and `deadnix` (`just lint`); `statix.toml` disables the empty-pattern and repeated-keys lints, and deadnix skips unused module arguments.
- **Timeouts and concurrency:** every job sets `timeout-minutes` (15 for lint jobs, 45 for `evaluate`, 5 for auto-merge, 30 for the flake update); `ci.yml` cancels superseded `pull_request` runs per ref but never runs on `main`. There is no Nix cache action: Determinate's `magic-nix-cache` is discontinued, so jobs rebuild from `cache.nixos.org`.
- **Other repos:** fanin (gomod, actions) and framehive (cargo) have their own `dependabot.yml` there.

Auto-merge needs "Allow auto-merge" enabled in the repository settings and the CI checks required by the `main` ruleset.
