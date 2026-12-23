#!/usr/bin/env bash
# Usage: modules/macos/worker-host/tests/check.sh — runs worker-check (check.sh) against a fake login shell, claude, gh, git, ssh, ssh-keygen, mise, hc and ps.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0

fake() { # fake <name> <body>
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/login" "$T/home/dev/worktrees" "$T/home/.claude" "$T/home/.ssh"
  for tool in claude git go node; do
    printf '#!/bin/sh\n' >"$T/login/$tool"
    chmod +x "$T/login/$tool"
  done
  ln -s "$(command -v printenv)" "$T/login/printenv"
  echo 'export GOMAXPROCS=4 GOMEMLIMIT=2GiB' >"$T/login.env"
  # Started with an empty environment, so its paths are baked in.
  fake login-shell "[ \"\$1\" = -c ] || exit 64
[ -n \"\${LEAK:-}\" ] && { echo leaked; exit; }
. '$T/login.env'
PATH='$T/login'
eval \"\$2\""
  # shellcheck disable=SC2016 # expands in the fake
  fake claude '[ "$*" = "auth status" ] && [ ! -e "$F/claude_out" ]'
  # shellcheck disable=SC2016
  fake gh '[ "$*" = "auth status" ] && [ ! -e "$F/gh_401" ]'
  # shellcheck disable=SC2016
  fake git 'cat "$F/git.$3" 2>/dev/null'
  # shellcheck disable=SC2016
  fake ssh '[ -e "$F/ssh_denied" ] && { echo "git@github.com: Permission denied (publickey)." >&2; exit 255; }
echo "Hi andy! You have successfully authenticated, but GitHub does not provide shell access." >&2; exit 1'
  # shellcheck disable=SC2016
  fake ssh-keygen '[ ! -e "$F/key_locked" ] && [ "$SSH_ASKPASS_REQUIRE" = force ]'
  # shellcheck disable=SC2016
  fake mise '[ "$1 $2" = "ls --missing" ] || exit 64; [ -e "$F/mise_fails" ] && exit 1; cat "$F/missing" 2>/dev/null; exit 0'
  # shellcheck disable=SC2016
  fake hc '[ "$1" = exec ] || exit 64; [ -e "$F/hc_fails" ] && exit 1; cat "$F/hc_claude"'
  # shellcheck disable=SC2016
  fake ps 'cat "$F/ps"'
  echo "$T/login/claude" >"$T/hc_claude"
  printf '  1 0 /sbin/launchd\n 50 1 /opt/homebrew/bin/claude\n 51 50 claude\n' >"$T/ps"
  echo me >"$T/git.user.name"
  echo me@example.org >"$T/git.user.email"
  echo true >"$T/git.commit.gpgsign"
  echo "$T/home/.ssh/id.pub" >"$T/git.user.signingkey"
  touch "$T/home/.ssh/id.pub" "$T/home/.claude/CLAUDE.md"
  fake claude-guard-bash 'exit 0'
  echo "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"command\":\"$T/bin/claude-guard-bash\"}]}]}}" >"$T/home/.claude/settings.json"
}

run() {
  env -i PATH="$T/bin:$PATH" F="$T" HOME="$T/home" USER=andy LEAK=1 \
    LOGIN_SHELL="$T/bin/login-shell" TOOLS="claude git go node" EXPECT_ENV="GOMAXPROCS=4 GOMEMLIMIT=2GiB" \
    WORKER_CLAUDE="$T/login/claude" CLAUDE="$T/bin/claude" \
    SSH="$T/bin/ssh" SSH_KEYGEN="$T/bin/ssh-keygen" PS="$T/bin/ps" \
    bash -euo pipefail "$here/../check.sh" "$@" >"$T/out" 2>&1
  echo $? >"$T/rc"
}

expect() { # expect <name> <rc> <pattern in the output>... ; every FAIL line needs a "->" line with the missing step
  cases=$((cases + 1))
  local name=$1 want=$2 rc bad="" pattern
  shift 2
  rc=$(cat "$T/rc")
  [ "$rc" = "$want" ] || bad="rc=$rc (want $want)"
  for pattern in "$@"; do
    grep -q -- "$pattern" "$T/out" || bad="$bad; no '$pattern'"
  done
  [ "$(grep -c FAIL "$T/out")" = "$(grep -c -- '->' "$T/out")" ] || bad="$bad; a FAIL without its step"
  if [ -n "$bad" ]; then
    echo "FAIL $name: $bad, output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup; run
expect "healthy" 0 "PATH of a non-interactive shell" "limits set" "toolchains installed" "claude is logged in" "gh is logged in" "commits can be signed" "GitHub accepts the SSH key" "hc starts" "1 claude session"

setup; rm "$T/login/go" "$T/login/node"; run
expect "tools missing on the non-interactive PATH" 1 "FAIL.*not on the PATH.*: go node" "just switch"

setup; mkdir "$T/brew"; cp "$T/login/claude" "$T/brew/"; sed "s|^PATH=.*|PATH='$T/brew:$T/login'|" "$T/bin/login-shell" >"$T/shell"; cat "$T/shell" >"$T/bin/login-shell"; run
expect "another claude first on the PATH" 1 "FAIL.*claude is $T/brew/claude"

setup; echo 'export GOMAXPROCS=4' >"$T/login.env"; run
expect "a limit is not set" 1 "FAIL.*limits.*GOMEMLIMIT" "just switch"

setup; echo 'export GOMAXPROCS=12 GOMEMLIMIT=2GiB' >"$T/login.env"; run
expect "a limit has another value" 1 "FAIL.*limits.*GOMAXPROCS=4"

setup; echo "node  24.1.0 (missing)" >"$T/missing"; run
expect "toolchain not installed" 1 "FAIL.*toolchains.*node" "mise install"

setup; touch "$T/mise_fails"; run
expect "mise itself fails" 1 "FAIL.*mise"

setup; rm -r "$T/home/dev/worktrees"; run
expect "worktree directory missing" 1 "FAIL.*dev/worktrees" "just switch"

setup; rm "$T/home/.claude/CLAUDE.md"; run
expect "global CLAUDE.md missing" 1 "FAIL.*CLAUDE.md"

setup; echo '{}' >"$T/home/.claude/settings.json"; run
expect "guard hook not configured" 1 "FAIL.*guard hook"

setup; rm "$T/bin/claude-guard-bash"; run
expect "guard hook points nowhere" 1 "FAIL.*guard hook"

setup; rm "$T/home/.claude/settings.json"; run
expect "no Claude Code settings" 1 "FAIL.*guard hook"

setup; touch "$T/claude_out"; run
expect "claude not logged in" 1 "FAIL.*claude is not logged in" "claude auth login"

setup; touch "$T/gh_401"; run
expect "gh login invalid" 1 "FAIL.*gh is not logged in" "gh auth login"

setup; rm "$T/git.user.email"; run
expect "git identity missing" 1 "FAIL.*git identity"

setup; echo false >"$T/git.commit.gpgsign"; run
expect "signing switched off" 1 "FAIL.*signing is off"

setup; rm "$T/home/.ssh/id.pub"; run
expect "signing key missing" 1 "FAIL.*signing key.*missing" "ssh-keygen"

setup; touch "$T/key_locked"; run
expect "signing key needs a passphrase" 1 "FAIL.*cannot sign" "ssh-add"

setup; touch "$T/ssh_denied"; run
expect "GitHub refuses the key" 1 "FAIL.*GitHub.*Permission denied" "ssh -T git@github.com"

setup; echo /opt/homebrew/bin/claude >"$T/hc_claude"; run
expect "hc core still has the old PATH" 1 "FAIL.*hc starts /opt/homebrew/bin/claude" "hc server restart --fresh"

setup; : >"$T/hc_claude"; run
expect "hc finds no claude" 1 "FAIL.*hc starts no claude" "hc server restart --fresh"

setup; touch "$T/hc_fails"; run
expect "hc does not answer" 1 "FAIL.*hc" "hc server"

setup; echo " 60 1 claude" >>"$T/ps"; run
expect "two workers at once" 1 "FAIL.*2 claude sessions"

setup; echo "  1 0 /sbin/launchd" >"$T/ps"; run
expect "no worker running" 0 "0 claude sessions"

setup; touch "$T/gh_401" "$T/claude_out" "$T/ssh_denied"; run
expect "goes on after a failure" 1 "claude is not logged in" "gh is not logged in" "Permission denied" "1 claude session"

setup; run --bogus
expect "unknown argument" 2 "usage: worker-check"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
