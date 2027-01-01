#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/door-sandbox.sh — runs door-sandbox against a fake sandbox-exec: what it passes on and what it refuses.
# shellcheck disable=SC2086 # mktemp's folder has no spaces
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
fails=0 cases=0
# shellcheck disable=SC2016 # expands in the fake
printf '#!/bin/sh\nprintf "%%s\\n" "$@"\necho "limits $(ulimit -v) $(ulimit -c) $(ulimit -t)"\necho "proxy ${https_proxy-}"\necho "token ${GIT_CONFIG_VALUE_2-}"\n' >"$S/sandbox-exec"
# shellcheck disable=SC2016
printf '#!/bin/sh\necho "$@" >>"%s/killed"\nexit 1\n' "$S" >"$S/pkill"
printf '#!/bin/sh\necho 8000000\n' >"$S/ps"
chmod +x "$S"/*
mkdir -p "$S/d/state"

expect() { # expect <name> <exit code> <line, or !text that is nowhere>... -- <arguments>...
  local name=$1 want=$2 lines=() out rc=0 line
  shift 2
  while [ "$1" != -- ]; do lines+=("$1"); shift; done
  shift
  cases=$((cases + 1))
  out=$(SANDBOX_EXEC=$S/sandbox-exec PKILL=${PKILL-$S/pkill} PS=${PS-$S/ps} GIT=/store/git CA_FILE=/ca PROFILES=$here/../door-sandbox DOOR=${DOOR-$S/d} SPOOL=/s SETTINGS=/e PROXY_PORT=47201 \
    bash -euo pipefail "$here/../door-sandbox/door-sandbox.sh" "$@" 2>&1) || rc=$?
  [ "$rc" = "$want" ] || { echo "FAIL $name: exit $rc: $out"; fails=$((fails + 1)); }
  for line in "${lines[@]}"; do
    if [[ $line = !* ]]; then ! grep -qF -- "${line#!}" <<<"$out"; else grep -qxF -- "$line" <<<"$out"; fi ||
      { echo "FAIL $name: '$line': $out"; fails=$((fails + 1)); }
  done
}
check() { # check <quarantine> <request> [<words flag>...]: the arguments that the runner gives
  echo check /store/door check -owner 1 -projects /p -clones $S/d/clones -quarantine "$1" -git /wrapped -off /e/off "${@:3}" "$2"
}
q=$S/d/work/check-12/quarantine r=$S/d/work/0123.0.a-1

# shellcheck disable=SC2046 # words
{
  expect "check" 0 DIR=$S/d/work/check-12 REQUEST=$r PROJECTS=/p OFF=/e/off OFF_FOLDER=/e WORDS1=/w1 WORDS2=/w2 /store/git "limits 12194304 0 300" "proxy " "!/wrapped" "!ONLINE" -- $(check $q $r -words /w1 -words /w2)
  expect "one file of words" 0 WORDS1=/w1 WORDS2=/w1 -- $(check $q $r -words /w1)
  expect "no words" 70 -- $(check $q $r)
  for bad in $S/d/work/quarantine $S/d/work/check-1/../x/quarantine /x/check-1/quarantine $S/d/work/check-1/quarantine/x; do expect "quarantine $bad" 70 "!DIR=" -- $(check $bad $r -words /w1); done
  for bad in $S/d/work/check-1 $S/d/state/state.json $S/d/work/1.0./x /x/1.0.a; do expect "request $bad" 70 "!DIR=" -- $(check $q $bad -words /w1); done
}
[ ! -e "$S/killed" ] || { echo "FAIL check: killed"; fails=$((fails + 1)); }
expect "git" 0 DIR=$S/d/clones/a-1.git ONLINE=no "proxy " "limits 12194304 0 300" -- git --git-dir=$S/d/clones/a-1.git init
[ "$(cat "$S/killed")" = "-KILL -U $(id -u)" ] || { echo "FAIL git: leftovers"; fails=$((fails + 1)); }
GIT_CONFIG_COUNT=3 GIT_CONFIG_VALUE_2=secret expect "git with a token" 0 DIR=$S/d/state/push ONLINE=yes "proxy http://127.0.0.1:47201" "token secret" -- git --git-dir=$S/d/state/push push
[ "$(GIT_CONFIG_COUNT=3 GIT_CONFIG_VALUE_2=secret expect "" 9 -- git --git-dir=$S/d/state/push push | grep -c secret)" = 1 ] || { echo "FAIL git: the token is in an argument"; fails=$((fails + 1)); }
for bad in --git-dir=$S/d/state --git-dir=$S/d/state/push/x --git-dir=$S/d/clones/../state.git --git-dir=$S/d/clones/a/b.git $S/d/state/push --version; do expect "git $bad" 70 "!DIR=" -- git "$bad" init; done
PS=false expect "no size" 70 "!DIR=" -- git --git-dir=$S/d/state/push init
PKILL=/nonexistent expect "no pkill" 70 "!DIR=" -- git --git-dir=$S/d/state/push init
killed=$(cat "$S/killed")
DOOR=/usr expect "git in another account" 70 "!DIR=" -- git --git-dir=/usr/state/push init
[ "$(cat "$S/killed")" = "$killed" ] || { echo "FAIL another account: killed"; fails=$((fails + 1)); }
expect "no command" 70 --
expect "unknown probe" 70 -- probe all

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
