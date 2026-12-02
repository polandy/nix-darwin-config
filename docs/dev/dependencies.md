# Dependency updates

- **Flake inputs:** `update-flake-lock.yml` opens a weekly `chore(flake): update inputs` PR.
- **GitHub Actions:** Dependabot (`.github/dependabot.yml`) opens one grouped weekly PR for minor and patch updates, with a 7-day cooldown. Every `uses:` is pinned to a commit hash with the tag as a trailing comment, which Dependabot keeps current.
- **Auto-merge:** `dependabot-automerge.yml` enables auto-merge (squash) on Dependabot PRs unless the update is a major one. It merges once the required checks are green.
- **Major updates:** Dependabot opens them as separate PRs that stay open; each becomes its own narrow task.
- **Workflow lint:** CI job `workflows` runs `actionlint` and `zizmor`; run both locally before pushing (see `CLAUDE.md`).
- **Nix lint:** CI job `nix-lint` runs `statix` and `deadnix` (`just lint`); `statix.toml` disables the empty-pattern and repeated-keys lints, and deadnix skips unused module arguments.
- **Other repos:** fanin (gomod, actions) and framehive (cargo) get their own `dependabot.yml` there; this repo has no such ecosystems.

Auto-merge needs "Allow auto-merge" enabled in the repository settings and the CI checks required by the `main` ruleset.
