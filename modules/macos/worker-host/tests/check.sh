#!/usr/bin/env bash
# Usage: modules/macos/worker-host/tests/check.sh — runs worker-check (check.sh) against a fake login shell, claude, gh, git, ssh, ssh-keygen, mise, hc, docker, colima, curl, socketfilterfw, id, dseditgroup and ps.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
CALLER_ENV=(CALLER=1)
SIZE="10 CPUs, 8 GB memory, 80 GB disk"

fake() { # fake <name> <body>
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}

vm() { # vm <status> <memory in bytes>
  echo '{"name":"trial","status":"Running","cpus":1,"memory":1073741824,"disk":1073741824}' >"$T/vm"
  echo "{\"name\":\"default\",\"status\":\"$1\",\"cpus\":10,\"memory\":$2,\"disk\":85899345920}" >>"$T/vm"
}

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/login" "$T/home/worker" "$T/home/dev/worktrees/wt" "$T/home/dev/proj/.git" "$T/home/.claude" "$T/home/.ssh" "$T/home/.local/bin"
  # A worktree has a .git file and needs no trust of its own.
  touch "$T/home/dev/worktrees/wt/.git"
  echo "{\"hasCompletedOnboarding\":true,\"secret\":\"s3cret\",\"projects\":{\"$T/home/dev/proj\":{\"hasTrustDialogAccepted\":true}}}" >"$T/home/.claude.json"
  for tool in home/worker/claude home/.local/bin/fanin login/git login/go login/node; do
    printf '#!/bin/sh\n' >"$T/$tool"
    chmod +x "$T/$tool"
  done
  ln -s "$(command -v printenv)" "$T/login/printenv"
  echo 'export GOMAXPROCS=4 GOMEMLIMIT=2GiB' >"$T/login.env"
  { cat "$T/login.env"; echo "export PATH='$T/home/worker:$T/bin:$PATH' F='$T' HOME='$T/home'"; } >"$T/core.env"
  # One for the login shell, one for the hc core; paths baked in, like the login shell's.
  for dir in login bin; do
    cat >"$T/$dir/docker" <<EOF
#!/bin/sh
case "\$*" in
  version) [ ! -e "$T/docker_down.$dir" ] && echo 29 ;;
  "compose version" | "buildx version") [ ! -e "$T/no_\$1" ] && echo v1 ;;
  *) exit 64 ;;
esac
EOF
    chmod +x "$T/$dir/docker"
  done
  printf '#!/bin/sh\n[ "$*" = "list --json" ] && %s "%s/vm"\n' "$(type -P cat)" "$T" >"$T/login/colima"
  chmod +x "$T/login/colima"
  vm Running 8589934592
  # Started with an empty environment, so its paths are baked in.
  fake login-shell "[ \"\$1\" = -c ] || exit 64
[ -n \"\${LEAK:-}\" ] && { echo leaked; exit; }
. '$T/login.env'
PATH='$T/home/worker:$T/login'
eval \"\$2\""
  # shellcheck disable=SC2016 # expands in the fake
  fake claude '[ "$*" = "auth status --json" ] || exit 64
[ -e "$F/claude_crash" ] && { echo "{"; exit 70; }
[ -e "$F/claude_out" ] && { echo "{\"loggedIn\": false}"; exit 1; }
echo "{\"loggedIn\": true}"; [ ! -e "$F/claude_rc" ]'
  # shellcheck disable=SC2016
  fake gh '[ "$*" = "auth status" ] && { [ ! -e "$F/gh_401" ] || [ -n "${GH_TOKEN:-}" ]; }'
  # shellcheck disable=SC2016
  fake git 'cat "$F/git.$3" 2>/dev/null'
  # shellcheck disable=SC2016
  fake ssh '[ -e "$F/ssh_denied" ] && { echo "git@github.com: Permission denied (publickey)." >&2; exit 255; }
echo "Hi andy! You have successfully authenticated, but GitHub does not provide shell access." >&2; exit 1'
  # shellcheck disable=SC2016
  fake ssh-keygen '{ [ ! -e "$F/key_locked" ] || [ -n "${SSH_AUTH_SOCK:-}" ]; } && [ "$SSH_ASKPASS_REQUIRE" = force ]'
  # shellcheck disable=SC2016
  fake mise '[ "$1 $2" = "ls --missing" ] || exit 64; [ -e "$F/mise_fails" ] && exit 1; cat "$F/missing" 2>/dev/null; exit 0'
  # Runs the program with the core's environment, not the caller's.
  # shellcheck disable=SC2016
  fake hc 'touch "$F/hc_called"
[ "$1 $2 $4" = "exec --timeout --cwd" ] || exit 64
[ -e "$F/hc_fails" ] && exit 1
cd "$5" || exit 64
shift 5
exec env -i /bin/bash -c ". \"\$0\"; exec \"\$@\"" "$F/core.env" "$@"'
  # shellcheck disable=SC2016
  fake ps 'case "$*" in *uid=*) cat "$F/core" ;; *) cat "$F/ps" ;; esac'
  # shellcheck disable=SC2016
  fake curl '[ "${*: -1}" = http://127.0.0.1:9100/metrics ] || exit 64; [ -e "$F/exporter_down" ] && exit 7; cat "$F/metrics"'
  # shellcheck disable=SC2016
  fake socketfilterfw 'cat "$F/firewall"'
  # shellcheck disable=SC2016
  fake id '[ "$*" = -u ] && exec '"$(type -P id)"' -u; [ "$*" = -un ] && exec cat "$F/account"; [ "$*" = "-u worker" ] && cat "$F/uid"'
  echo andy >"$T/account"
  # Like Apple's: the answer on stdout, exit 67 for "no"; reading a group that does not exist fails.
  # shellcheck disable=SC2016
  fake dseditgroup 'case "$*" in
  "-o checkmember -m worker "*) grep -qx "$5" "$F/groups" && { echo "yes worker is a member of $5"; exit 0; }; [ -e "$F/directory_down" ] && exit 70; echo "no worker is NOT a member of $5"; exit 67 ;;
  "-o read com.apple.access_ssh") [ ! -e "$F/ssh_open" ] ;;
  *) exit 64 ;;
esac'
  # shellcheck disable=SC2016
  fake fanind-keys '[ ! -e "$F/no_address" ] && echo key'
  echo 550 >"$T/uid"
  echo com.apple.access_ssh >"$T/groups"
  echo 'node_exporter_build_info{version="1"} 1' >"$T/metrics"
  echo "Firewall is disabled. (State = 0)" >"$T/firewall"
  echo 1 >"$T/exporter-pf.loaded"
  echo "$(id -u) /run/current-system/sw/bin/hc serve" >"$T/core"
  printf '  1 0 /sbin/launchd\n 50 1 /opt/homebrew/bin/claude\n 51 50 claude\n' >"$T/ps"
  echo me >"$T/git.user.name"
  echo me@example.org >"$T/git.user.email"
  echo true >"$T/git.commit.gpgsign"
  echo "$T/home/.ssh/id.pub" >"$T/git.user.signingkey"
  touch "$T/home/.ssh/id.pub" "$T/home/.claude/CLAUDE.md"
  # shellcheck disable=SC2016
  fake claude-guard-bash '[[ $(cat) == *"rm /x"* ]] && echo "{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}"'
  echo "{\"hooks\":{\"PreToolUse\":[{\"hooks\":[{\"command\":\"$T/bin/claude-guard-bash\"}]}]}}" >"$T/home/.claude/settings.json"
}

run() {
  env -i PATH="$T/bin:$PATH" F="$T" HOME="$T/home" USER=andy LEAK=1 "${CALLER_ENV[@]}" \
    LOGIN_SHELL="$T/bin/login-shell" TOOLS="claude git go node" EXPECT_ENV="GOMAXPROCS=4 GOMEMLIMIT=2GiB" \
    WORKER_CLAUDE=worker/claude CLAUDE="$T/bin/claude" \
    DOCKER_SIZE="$SIZE" DOCKER_JOB=system/colima DOCKER_LOG=/colima.log MAX_WORKERS=2 WARN_SESSIONS=3 \
    EXPORTER_URL="${EXPORTER-http://127.0.0.1:9100}" EXPORTER_PF_LOADED="$T/exporter-pf.loaded" EXPORTER_CLIENTS=/etc/node-exporter/allowed-clients FIREWALL="$T/bin/socketfilterfw" \
    FANIND_USER="${FANIND-worker}" FANIND_UID=550 FANIND_KEYS="$T/bin/fanind-keys" FANIND_CLIENTS=/etc/worker-host/allowed-clients DSEDITGROUP="$T/bin/dseditgroup" \
    SSH="$T/bin/ssh" SSH_KEYGEN="$T/bin/ssh-keygen" PS="$T/bin/ps" \
    bash -euo pipefail "$here/../check.sh" "$@" >"$T/out" 2>&1
  echo $? >"$T/rc"
}

as_worker() { # fanind's account: a git identity, but no key, gh login or Docker
  echo worker >"$T/account"
  rm "$T/git.commit.gpgsign" "$T/git.user.signingkey" "$T/home/.ssh/id.pub"
  touch "$T/gh_401" "$T/ssh_denied" "$T/docker_down.login" "$T/docker_down.bin"
}

expect() { # expect <name> <rc> <pattern in the output>... ; every FAIL or warn line needs a "->" line with the missing step
  cases=$((cases + 1))
  local name=$1 want=$2 rc bad="" pattern
  shift 2
  rc=$(cat "$T/rc")
  ! grep -q s3cret "$T/out" || bad="prints ~/.claude.json"
  [ "$rc" = "$want" ] || bad="$bad; rc=$rc (want $want)"
  for pattern in "$@"; do
    grep -q -- "$pattern" "$T/out" || bad="$bad; no '$pattern'"
  done
  [ "$(grep -cE 'FAIL|warn' "$T/out")" = "$(grep -c -- '->' "$T/out")" ] || bad="$bad; a FAIL without its step"
  if [ -n "$bad" ]; then
    echo "FAIL $name: $bad, output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup; run
expect "healthy" 0 "PATH of a non-interactive shell" "limits set" "toolchains installed" "claude is logged in" "gh is logged in" "commits can be signed" "GitHub accepts the SSH key" "hc starts.*with the limits" "Docker answers, VM with $SIZE" "compose and buildx" "Docker answers through hc" "sessions open: 1 (planned: 2 working)" "node_exporter answers" "pf allowlist loaded: 1 client" "account worker: no administrator" "fanind's SSH key is bound"

setup; rm "$T/login/go" "$T/login/node"; run
expect "tools missing on the non-interactive PATH" 1 "FAIL.*not on the PATH.*: go node" "just switch"

setup; mkdir "$T/brew"; cp "$T/home/worker/claude" "$T/brew/"; sed "s|^PATH=.*|PATH='$T/brew:$T/login'|" "$T/bin/login-shell" >"$T/shell"; cat "$T/shell" >"$T/bin/login-shell"; run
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

setup; fake claude-guard-bash 'exit 0'; run
expect "guard hook without the rm and mv rule" 1 "FAIL.*guard hook does not ask before rm" "just switch"

setup; rm "$T/home/.claude/settings.json"; run
expect "no Claude Code settings" 1 "FAIL.*guard hook"

setup; touch "$T/claude_out"; run
expect "claude not logged in" 1 "FAIL.*claude is not logged in" "claude auth login"

setup; touch "$T/claude_crash"; run
grep -q "not logged in" "$T/out" && { echo "FAIL a crash is reported as a missing login"; fails=$((fails + 1)); }
expect "claude auth status gives no answer" 1 "FAIL.*no answer through hc (exit 70)" "hc exec --cwd"

setup; touch "$T/claude_rc"; run
expect "logged in despite a non-zero exit" 0 "claude is logged in"

setup; echo "0 /run/current-system/sw/bin/hc serve" >"$T/core"; run
[ -e "$T/hc_called" ] && { echo "FAIL hc is called without a core of this user, which starts one"; fails=$((fails + 1)); }
expect "no hc core running" 1 "FAIL.*no hc core runs" "hc ls" "Docker answers, VM" "sessions open: 1"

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

setup; echo "export PATH='$T/bin:$PATH'" >>"$T/core.env"; run
expect "hc core still has the old PATH" 1 "FAIL.*hc starts $T/bin/claude" "hc server restart --fresh"

setup; mkdir "$T/bare"; cp "$T/bin/gh" "$T/bin/git" "$T/bare/"; for tool in bash sh env cat printenv true; do ln -s "$(type -P "$tool")" "$T/bare/$tool"; done; echo "export PATH='$T/bare'" >>"$T/core.env"; run
expect "hc finds no claude" 1 "FAIL.*hc starts no claude" "hc server restart --fresh"

setup; echo 'export GOMEMLIMIT=1GiB' >>"$T/core.env"; run
expect "hc core still has the old limits" 1 "ok.*limits set" "FAIL.*hc starts programs without GOMEMLIMIT=2GiB" "hc server restart --fresh"

setup; touch "$T/key_locked"; CALLER_ENV=(SSH_AUTH_SOCK=/agent); run
expect "only the caller's agent can sign" 1 "FAIL.*cannot sign" "hc server restart --fresh"

setup; touch "$T/key_locked"; echo 'export SSH_AUTH_SOCK=/agent' >>"$T/core.env"; CALLER_ENV=(CALLER=1); run
expect "the hc core's agent can sign" 0 "commits can be signed"

setup; touch "$T/gh_401"; CALLER_ENV=(GH_TOKEN=x); run
expect "only the caller has a gh token" 1 "FAIL.*gh is not logged in"
CALLER_ENV=(CALLER=1)

setup; touch "$T/hc_fails"; run
expect "hc does not answer" 1 "FAIL.*hc runs no program" "logins and signing not checked" "hc server status"

setup; printf ' 60 1 claude\n 61 1 claude\n' >>"$T/ps"; run
expect "more sessions than planned to work" 0 "ok.*sessions open: 3 (planned: 2 working)"

setup; printf ' 60 1 claude\n 61 1 claude\n 62 1 claude\n' >>"$T/ps"; run
expect "sessions above the warning limit" 0 "warn.*sessions open: 4, more than 3" "hc ls"

setup; echo "  1 0 /sbin/launchd" >"$T/ps"; run
expect "no worker running" 0 "sessions open: 0"

setup; touch "$T/docker_down.login" "$T/docker_down.bin"; run
expect "Docker does not answer" 1 "FAIL.*Docker does not answer in a non-interactive shell" "tail /colima.log.*kickstart -k system/colima" "FAIL.*through hc"

setup; vm Stopped 8589934592; run
expect "Docker answers from another VM" 1 "FAIL.*Docker does not answer in a non-interactive shell"

setup; vm Running 12884901888; run
expect "VM still has its old size" 1 "FAIL.*VM has 10 CPUs, 12 GB memory, 80 GB disk, not $SIZE" "kickstart -k system/colima"

setup; rm "$T/login/colima"; run
expect "colima missing" 1 "FAIL.*Docker does not answer"

setup; touch "$T/no_buildx"; run
expect "a docker plugin is missing" 1 "FAIL.*docker finds no buildx" "just switch"

setup; touch "$T/docker_down.bin"; run
expect "Docker fails only through hc" 1 "ok.*Docker answers, VM" "FAIL.*Docker does not answer through hc" "hc server restart --fresh"

setup; touch "$T/docker_down.login" "$T/docker_down.bin"; SIZE="" run
expect "host without containers" 0 "GitHub accepts"

setup; touch "$T/gh_401" "$T/claude_out" "$T/ssh_denied"; run
expect "goes on after a failure" 1 "claude is not logged in" "gh is not logged in" "Permission denied" "Docker answers" "sessions open: 1"

setup; touch "$T/exporter_down"; run
expect "node_exporter down" 1 "FAIL.*node_exporter does not answer" "kickstart -k system/org.nixos.prometheus-node-exporter" "pf allowlist loaded: 1 client"

setup; echo "hello" >"$T/metrics"; run
expect "another server on the exporter's port" 1 "FAIL.*node_exporter does not answer"

setup; rm "$T/exporter-pf.loaded"; run
expect "exporter's pf allowlist never loaded" 1 "FAIL.*not loaded in the last 10 minutes" "kickstart system/org.nixos.node-exporter-pf"

setup; touch -t 202001010000 "$T/exporter-pf.loaded"; run
expect "exporter's pf allowlist stale" 1 "FAIL.*not loaded in the last 10 minutes"

setup; echo 0 >"$T/exporter-pf.loaded"; run
expect "exporter's pf allowlist without clients" 1 "FAIL.*loopback only" "/etc/node-exporter/allowed-clients"

setup; echo "Firewall is enabled. (State = 1)" >"$T/firewall"; run
expect "application firewall on" 0 "warn.*application firewall"

setup; touch "$T/exporter_down"; rm "$T/exporter-pf.loaded"; EXPORTER="" run
expect "host without node_exporter" 0 "sessions open: 1"

setup; rm "$T/uid"; run
expect "fanind's account missing" 1 "FAIL.*account worker missing" "just switch"

setup; echo 502 >"$T/uid"; run
expect "fanind's account has another uid" 1 "FAIL.*account worker has uid 502, not 550"

setup; echo admin >>"$T/groups"; run
expect "fanind's account is an administrator" 1 "FAIL.*worker.*administrator" "dseditgroup -o edit -d worker -t user admin"

setup; touch "$T/directory_down"; run
expect "membership unknown is no pass" 1 "FAIL.*worker.*administrator"

setup; : >"$T/groups"; run
expect "Remote Login does not admit fanind's account" 1 "FAIL.*Remote Login.*worker" "dseditgroup -o edit -a worker -t user com.apple.access_ssh"

setup; : >"$T/groups"; touch "$T/ssh_open"; run
expect "Remote Login open to all accounts" 0 "account worker: no administrator"

setup; touch "$T/no_address"; run
expect "fanind's key without an address" 1 "FAIL.*fanind's SSH key.*/etc/worker-host/allowed-clients" "docs/user/ammi.md"

setup; rm "$T/uid"; touch "$T/no_address"; FANIND="" run
expect "host without fanind's account" 0 "sessions open: 1"

setup; echo '{"projects":{}}' >"$T/home/.claude.json"; run
expect "first-run onboarding not done" 1 "FAIL.*first-run onboarding" "FAIL.*not trusted.*: dev/proj$"

setup; rm "$T/home/.claude.json"; run
expect "Claude Code never started" 1 "FAIL.*first-run onboarding" "FAIL.*not trusted"

setup; mkdir -p "$T/home/dev/other project/.git"; echo '{' >"$T/home/.claude.json"; run
expect "unreadable .claude.json is no pass" 1 "FAIL.*first-run onboarding" "FAIL.*not trusted.*: dev/other project, dev/proj$"

setup; mkdir -p "$T/home/dev/new/.git"; run
expect "a checkout is not trusted" 1 "ok.*onboarding" "FAIL.*not trusted.*: dev/new$" "trust the folder"

setup; mkdir "$T/home/dev/notes"; run
expect "a directory without a checkout needs no trust" 0 "project checkouts under .* trusted: 1"

setup; rm -r "$T/home/dev/proj"; run
expect "no checkout yet" 0 "project checkouts under .* trusted: 0"

setup; as_worker; run
grep -qE 'gh is|GitHub|be signed|Docker answers' "$T/out" && { echo "FAIL fanind's account is checked for what it does not need"; fails=$((fails + 1)); }
expect "healthy in fanind's account" 0 "account worker, for fanind's workers" "PATH of a non-interactive shell" "claude is logged in" "hc starts $T/home/worker/claude" "git identity set" "no Docker" "fanin binary" "account worker: no administrator" "fanind's SSH key is bound"

setup; as_worker; rm "$T/docker_down.login"; run
expect "Docker reachable from fanind's account" 1 "FAIL.*Docker answers in this account" "docker context ls"

setup; as_worker; rm "$T/docker_down.bin"; run
expect "Docker reachable from fanind's account through hc" 1 "FAIL.*Docker answers in this account"

setup; as_worker; SIZE="" run
expect "fanind's account on a host without containers" 0 "no Docker"

setup; as_worker; rm "$T/git.user.email"; run
expect "no git identity in fanind's account" 1 "FAIL.*git identity"

setup; as_worker; echo true >"$T/git.commit.gpgsign"; run
expect "signing on in fanind's account, which has no key" 1 "FAIL.*signing is on"

setup; as_worker; rm "$T/home/.local/bin/fanin"; run
expect "no fanin binary in fanind's account" 1 "FAIL.*fanin.*missing" "docs/user/ammi.md"

setup; as_worker; echo "0 /run/current-system/sw/bin/hc serve" >"$T/core"; touch "$T/claude_out"; run
expect "no hc core in fanind's account" 1 "FAIL.*no hc core runs" "sudo -iu worker"

setup; echo worker >"$T/account"; FANIND="" run
expect "an account named worker without fanind is a plain one" 0 "commits can be signed"

setup; run --bogus
expect "unknown argument" 2 "usage: worker-check"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
