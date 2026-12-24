#!/usr/bin/env bash
# Usage: modules/macos/worker-host/tests/zsh.sh </etc/zshrc> <completionInit of fanind's account> <completionInit of the primary user>
# Starts zsh without a terminal and with an insecure directory in the fpath, as Homebrew's is for an account that does not own it.
set -euo pipefail
etc=$1 worker=$2 primary=$3
T=$(mktemp -d)
trap 'rm -r "$T"' EXIT
fails=0

mkdir "$T/insecure" "$T/home"
echo '#compdef foo' >"$T/insecure/_foo"
chmod g+w "$T/insecure"
default=$(/bin/zsh -fc 'echo $FPATH')

start() { # start <completionInit>: prints what compinit says, then whether completion works and knows _foo
  env -i HOME="$T/home" TERM=dumb PATH=/usr/bin:/bin FPATH="$T/insecure:$default" \
    /bin/zsh -fc "$1"$'\n''echo "ready=$+functions[compdef] git=$+_comps[git] foo=$+_comps[foo]"' </dev/null 2>&1 || true
  rm -f "$T/home/.zcompdump"
}

expect() { # expect <name> <pattern> <output>
  if ! grep -q -- "$2" <<<"$3"; then
    printf "FAIL %s: no '%s' in:\n%s\n" "$1" "$2" "$3"
    fails=$((fails + 1))
  fi
}

if grep -qw compinit "$etc"; then
  echo "FAIL /etc/zshrc runs compinit, with the question, in every account"
  fails=$((fails + 1))
fi

out=$(start "$worker")
expect "fanind's account gets completion without the insecure directory" "ready=1 git=1 foo=0" "$out"
if grep -qE 'insecure|aborted' <<<"$out"; then
  echo "FAIL fanind's account is asked about insecure directories"
  fails=$((fails + 1))
fi

# Without a terminal the question ends compinit.
expect "the primary user is still asked" "initialization aborted" "$(start "$primary")"

echo "$fails failed"
[ "$fails" = 0 ]
