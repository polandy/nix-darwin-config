---
name: pr-review
description: Quality review of a pull request for this Nix config repo (docs sync, CLAUDE.md rules, Nix implementation, secrets, CI mirror, signed commits, branch freshness). Posts the verdict as a PR comment. Use when asked to review a PR by number or branch, or "local diff, no PR yet" to review git diff origin/main...HEAD without posting.
argument-hint: <PR number or branch>
context: fork
agent: general-purpose
---

# PR Quality Review

This skill runs in a forked context: a fresh agent that sees `CLAUDE.md` and the arguments, none of the author's conversation. Judge the pull request as it stands (diff, description, checks), not the session's intentions; every step below works from `$ARGUMENTS` and the repository alone. The caller gets the verdict back.

You review a pull request for this Nix config repo (nix-darwin, home-manager, system-manager). The PR is given in `$ARGUMENTS` (a number or branch; if omitted, use the PR of the current branch via `gh pr view`). If the argument says "local diff, no PR yet", review `git diff origin/main...HEAD`, post no comment and return the findings.

Work through all sections in order, collect findings, fix what the sections say to fix, and finish with the verdict. Do not wait for CI: read the checks if they have finished and report pending ones as pending. In local-diff mode skip every step that needs a PR (`gh pr ...`, CI status, merging, posting).

## 0. Gather context

- `gh pr view <PR> --json title,body,baseRefName,headRefName,mergeStateStatus,statusCheckRollup` and `gh pr diff <PR>`.
- Work in the PR's worktree (`~/.worktrees/nix-darwin-config/<branch>`, see `CLAUDE.md`) so you can evaluate and build.
- Read the PR description and linked docs first: the review checks the change against its stated intent.
- `CLAUDE.md` and `README.md` are the standard. If they disagree with this skill, the files win.

## 1. Docs sync

- `README.md` still matches the change (host table, tool rules, install steps, secrets).
- User-facing behaviour (keybindings, units, host-local files, troubleshooting) is in `docs/user/`; design notes and runbooks are in `docs/dev/`. Docs live only in those two folders.
- Docs must not describe behaviour the PR removed.

## 2. Implementation

- Follows the repo's placement rules (README "Rule"): nixpkgs CLI tool via `programs.<name>` or `generic/cli-tools.nix`, system-integrated packages in metapac, never a package in both.
- Host-specific code stays under `hosts/<host>` or its module; shared code is not host-conditional without need.
- No dead options, unused `let` bindings, commented-out code or leftover TODOs.
- Comments are one line at most, only for something non-obvious; rationale belongs in the README or `docs/`.
- Nix style: formatted by `nix fmt` (CI checks it), no `with pkgs;` at file scope, no hardcoded store paths, no impure `builtins.getEnv`/absolute paths where an option exists.
- systemd/system-manager units: sandboxing and restart policy are deliberate; paths and users are options, not literals.
- Flake inputs: a changed `flake.lock` needs a reason in the PR; `inputs.*.follows` kept consistent.

## 3. Secrets and privacy

- No plaintext secret, token, key or private hostname/IP in the diff; secrets go through sops-nix in `secrets/` and are encrypted (`sops:` block present).
- `.sops.yaml` creation rules still cover every new secrets file.
- Check `git diff origin/main...HEAD` for the home path of other people, emails and API keys.

## 4. Verification

- Run the local CI mirror, as far as it works on this host (CI: `.github/workflows/ci.yml`):
  - `nix run .#formatter.x86_64-linux -- --check .`
  - `nix eval --raw '.#<attr>.drvPath'` for each configuration the diff can affect (`systemConfigs.<host>`, `homeConfigurations."andy@<host>".activationPackage`, `darwinConfigurations.<host>.system`; darwin only evaluates on macOS).
- A formatting failure is fixed with `just fmt`. A red step is a fix, never "flaky" and never re-run to get green: find the root cause.
- Never run `switch` or `darwin-rebuild switch` as part of a review.

## 5. Commits and CI status

- Every commit is signed (`main` requires signatures): `git log --show-signature origin/main..HEAD`; an unsigned commit is a blocker. Needs a loaded key (`ssh-add -L`).
- Conventional Commits (feat|fix|docs|chore|refactor|test|ci), no attribution lines.
- `gh pr checks <PR>`; read failures with `gh run view --log-failed`, fix them on the branch, run the mirror from section 4, commit, push.

## 6. Branch freshness

Do this before the verdict, so the review covers the final head commit.

- `git fetch origin && git rev-list --count HEAD..origin/main`. If behind, `git merge origin/main` and push normally. Never rebase, never force-push. After a merge, re-run sections 1-5.

## 7. Verdict

1. **Summary**: what the PR does.
2. **Findings** per section: ok / issue (file:line) / fixed by me (commit).
3. **Blockers**: what must change and you could not fix.
4. **Merge readiness**: exactly one line, `Merge readiness: ready` or `Merge readiness: not ready`, and never use that phrase anywhere else in the comment. Never merge: the owner merges (squash, hand-written Conventional Commit, no attribution lines).

## 8. Post the verdict

After the last push, post the verdict as a comment on the PR:

```
gh pr comment <PR> --body '<verdict, GitHub-flavored markdown>'
```

- English. Start with `## PR quality review` (this heading and the `Merge readiness:` line are what the merge gate parses, keep them verbatim) and use the structure of section 7.
- Name the head commit the review covers.
- If an earlier comment from this skill exists, edit it by id (`gh api -X PATCH repos/{owner}/{repo}/issues/comments/<id> -f body=...`, found by its heading) instead of stacking; never `--edit-last`.
