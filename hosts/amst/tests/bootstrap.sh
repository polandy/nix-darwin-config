#!/usr/bin/env bash
# Usage: hosts/amst/tests/bootstrap.sh — runs bootstrap.sh in a scratch root against fake macOS, Homebrew, Nix and Ollama commands.
# CI also runs it on macOS with /bin/bash, the bash 3.2 a fresh Mac has.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
KEY_A="ssh-ed25519 AAAAaaaa"
KEY_B="ssh-ed25519 AAAAbbbb"

fake() { # fake <path>, body on stdin
  mkdir -p "$(dirname "$1")"
  { printf '#!/bin/bash\n'; cat; } >"$1"
  chmod +x "$1"
}

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/home/.ssh" "$T/root/etc"
  printf '%s one\n%s two\n' "$KEY_A" "$KEY_B" >"$T/config_keys"
  echo Darwin >"$T/uname"
  echo 501 >"$T/uid"
  echo andy >"$T/user"
  fake "$T/bin/uname" <<<'cat "$F/uname"'
  fake "$T/bin/id" <<<'case "$1" in -u) cat "$F/uid" ;; -un) cat "$F/user" ;; esac'
  fake "$T/bin/fdesetup" <<<'[ -e "$F/filevault_on" ]'
  fake "$T/bin/sleep" <<<'if [ "$1" = 50 ]; then exec /bin/sleep 0.2; fi; echo "sleep $1" >>"$F/log"'
  fake "$T/bin/launchctl" <<<'echo "launchctl $*" >>"$F/log"; [ -e "$F/pf_jobs" ]'
  # No owner and group: tests do not run as root.
  fake "$T/bin/install" <<<'echo "install $*" >>"$F/log"; mkdir -p "${@: -1}"'
  fake "$T/bin/sudo" <<'SH'
[ "$*" = "-n true" ] && exit 0
echo "sudo $*" >>"$F/log"
[ -e "$F/switched" ] && echo "sudo $*" >>"$F/sudo_after_switch"
if [ "$1" = -v ]; then [ ! -e "$F/sudo_denied" ]; exit; fi
exec "$@"
SH
  fake "$T/bin/curl" <<'SH'
echo "curl $*" >>"$F/log"
[ -e "$F/offline" ] && exit 6
case "$*" in
  *Homebrew*) echo 'mkdir -p "$R/opt/homebrew/bin"; cp "$F/stock/brew" "$R/opt/homebrew/bin/brew"' ;;
  *determinate*) echo 'd="$R/nix/var/nix/profiles/default/bin"; mkdir -p "$d"; cp "$F/stock/nix" "$d/nix"' ;;
esac
SH
  fake "$T/bin/git" <<'SH'
echo "git $*" >>"$F/log"
case "$1" in
  clone) mkdir -p "${@: -1}/.git" ;;
  -C) echo main ;;
esac
SH
  fake "$T/stock/brew" </dev/null
  fake "$T/stock/nix" <<'SH'
echo "nix $*" >>"$F/log"
case "$1 $3" in
  "eval "*.system.primaryUser) echo andy ;;
  "eval "*.my.ollama.defaultModel) printf 'm:mlx' ;;
  "eval "*.my.headless.ssh.authorizedKeys) cat "$F/config_keys" ;;
  "run "*)
    [ -e "$F/switch_fails" ] && exit 1
    touch "$F/switched"
    mkdir -p "$R/etc/ssh/nix_authorized_keys.d" "$R/run/current-system/sw/bin" "$R/opt/homebrew/bin"
    [ -e "$F/keys_not_installed" ] || cp "$F/config_keys" "$R/etc/ssh/nix_authorized_keys.d/andy"
    cp "$F/stock/ollama" "$R/opt/homebrew/bin/ollama"
    cp "$F/stock/ollama-check" "$R/run/current-system/sw/bin/ollama-check" ;;
  *) exit 64 ;;
esac
SH
  fake "$T/stock/ollama" <<'SH'
echo "ollama $*" >>"$F/log"
case "$1" in
  list)
    [ -e "$F/ollama_down" ] && exit 1
    n=$(cat "$F/list_fails" 2>/dev/null || echo 0)
    if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$F/list_fails"; exit 1; fi
    exit 0 ;;
  show) grep -qx "$2" "$F/models" 2>/dev/null ;;
  pull) [ ! -e "$F/pull_fails" ] && echo "$2" >>"$F/models" ;;
esac
SH
  fake "$T/stock/ollama-check" <<<'echo "ollama-check $*" >>"$F/log"; [ ! -e "$F/check_fails" ]'
}

# run [<VAR=value>...]; the typed input comes from $T/input
run() {
  : >"$T/log"
  touch "$T/input"
  env -i PATH="$T/bin:/usr/bin:/bin" HOME="$T/home" F="$T" R="$T/root" BOOTSTRAP_ROOT="$T/root" "$@" \
    /bin/bash "$here/../bootstrap.sh" <"$T/input" >"$T/out" 2>&1
  echo $? >"$T/rc"
}

bad() {
  echo "FAIL $1, output:"
  sed 's/^/    /' "$T/out" "$T/log"
  fails=$((fails + 1))
}
expect() { # expect <name> <rc> <pattern in the output>
  cases=$((cases + 1))
  if [ "$(cat "$T/rc")" != "$2" ] || ! grep -qF -- "$3" "$T/out"; then bad "$1: rc=$(cat "$T/rc") (want $2, '$3')"; fi
}
logged() { # logged <name> <pattern> <number of lines in the log>
  cases=$((cases + 1))
  local n
  n=$(grep -cE -- "$2" "$T/log")
  [ "$n" = "$3" ] || bad "$1: '$2' logged $n times (want $3)"
}
same() { # same <name> <got> <want>
  cases=$((cases + 1))
  [ "$2" = "$3" ] || bad "$1: '$2' (want '$3')"
}
end() { rm -rf "$T"; }

SWITCH='^nix run .*switch --flake .*#amst$'

setup; echo 192.0.2.1 >"$T/input"; run
expect "fresh Mac" 0 "Setup complete"
same "the typed address for Ollama" "$(cat "$T/root/etc/ollama/allowed-clients")" 192.0.2.1
same "the typed address for node_exporter" "$(cat "$T/root/etc/node-exporter/allowed-clients")" 192.0.2.1
logged "one password prompt" '^sudo -v$' 1
same "no sudo after the switch" "$(cat "$T/sudo_after_switch" 2>/dev/null)" ""
logged "exactly one pull" '^ollama pull' 1
logged "the configured model" '^ollama pull m:mlx$' 1
same "the health check comes last" "$(tail -1 "$T/log")" "ollama-check --load"
logged "no Tailscale" 'tailscale' 0
run
expect "second run" 0 "already done: m:mlx"
logged "second run: switches again" "$SWITCH" 1
logged "second run: no download or clone" '^(curl|ollama pull|git clone)' 0
end

setup; run CLIENT_ADDRESS=198.51.100.0/24
expect "address from the environment" 0 "Setup complete"
same "address from the environment: file" "$(cat "$T/root/etc/ollama/allowed-clients")" 198.51.100.0/24
end

setup; mkdir "$T/root/etc/ollama"; echo 192.0.2.9 >"$T/root/etc/ollama/allowed-clients"; touch "$T/pf_jobs"; run CLIENT_ADDRESS=192.0.2.1
expect "one client file exists" 0 "Setup complete"
same "an existing client file stays" "$(cat "$T/root/etc/ollama/allowed-clients")" 192.0.2.9
logged "a loaded pf job is kickstarted" '^launchctl kickstart system/org.nixos.node-exporter-pf$' 1
logged "only for a new file" 'kickstart .*ollama' 0
end

setup; run
expect "no address" 1 "no client address"
logged "no address: nothing done" . 0
end

for address in 192.0.2.256 192.0.2 2001:db8::1 0.0.0.0/0 192.0.2.1/33 "192.0.2.1 any"; do
  setup; run CLIENT_ADDRESS="$address"
  expect "address '$address'" 1 "is not an IPv4 address or CIDR"
  logged "address '$address': nothing done" . 0
  end
done

setup; echo Linux >"$T/uname"; run
expect "not a Mac" 1 "run this on the Mac"
end

setup; echo 0 >"$T/uid"; run
expect "as root" 1 "not as root"
end

setup; touch "$T/filevault_on"; run CLIENT_ADDRESS=192.0.2.1
expect "FileVault on" 1 "FileVault is on"
logged "FileVault on: nothing done" . 0
end

setup; touch "$T/sudo_denied"; run CLIENT_ADDRESS=192.0.2.1
expect "sudo refused" 1 "sudo (asked once"
logged "sudo refused: nothing installed" '^(curl|install)' 0
end

setup; touch "$T/offline"; run CLIENT_ADDRESS=192.0.2.1
expect "Homebrew installer not reachable" 6 "Homebrew"
logged "Homebrew installer not reachable: stops" '^(git|nix)' 0
end

setup; echo bob >"$T/user"; run CLIENT_ADDRESS=192.0.2.1
expect "another account" 1 "run as andy"
logged "another account: no switch" "$SWITCH" 0
end

setup; echo "ssh-ed25519 AAAAcccc laptop" >"$T/home/.ssh/authorized_keys"; run CLIENT_ADDRESS=192.0.2.1 SSH_CONNECTION=x
expect "a key that would be locked out" 1 "ssh-ed25519 AAAAcccc"
logged "a key that would be locked out: no switch" "$SWITCH" 0
end

setup; run CLIENT_ADDRESS=192.0.2.1 SSH_CONNECTION=x
expect "SSH with a password" 1 "logged in with a password"
logged "SSH with a password: no switch" "$SWITCH" 0
end

setup; printf '# ssh-ed25519 AAAAcccc old\nfrom="192.0.2.1" %s me\n' "$KEY_B" >"$T/home/.ssh/authorized_keys"; run CLIENT_ADDRESS=192.0.2.1 SSH_CONNECTION=x
expect "SSH with a configured key" 0 "Setup complete"
run SSH_CONNECTION=x
expect "SSH with a configured key, second run" 0 "Setup complete"
echo "$KEY_A one" >"$T/config_keys"; run SSH_CONNECTION=x
expect "a key dropped from the configuration" 1 "$KEY_B"
logged "a key dropped from the configuration: no switch" "$SWITCH" 0
end

setup; : >"$T/config_keys"; run CLIENT_ADDRESS=192.0.2.1
expect "no configured key" 1 "no SSH key for andy"
logged "no configured key: no switch" "$SWITCH" 0
end

setup; touch "$T/switch_fails"; run CLIENT_ADDRESS=192.0.2.1
expect "the switch fails" 1 "nix-darwin: switch"
logged "the switch fails: no model" '^ollama' 0
end

setup; touch "$T/keys_not_installed"; run CLIENT_ADDRESS=192.0.2.1
expect "keys missing after the switch" 1 "Keep this session open"
end

setup; echo 2 >"$T/list_fails"; run CLIENT_ADDRESS=192.0.2.1
expect "Ollama starts late" 0 "Setup complete"
logged "Ollama starts late: waits" '^sleep 5$' 2
end

setup; touch "$T/ollama_down"; run CLIENT_ADDRESS=192.0.2.1
expect "Ollama never answers" 1 "does not answer after 300s"
logged "Ollama never answers: no pull" '^ollama pull' 0
end

setup; touch "$T/pull_fails"; run CLIENT_ADDRESS=192.0.2.1
expect "the pull fails" 1 "Model m:mlx"
logged "the pull fails: no health check" '^ollama-check' 0
end

setup; touch "$T/check_fails"; run CLIENT_ADDRESS=192.0.2.1
expect "the health check fails" 1 "ollama-check found problems"
end

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
