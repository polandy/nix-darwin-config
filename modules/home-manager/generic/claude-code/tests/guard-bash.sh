#!/usr/bin/env bash
# Usage: modules/home-manager/generic/claude-code/tests/guard-bash.sh [hook] — runs the guard hook against guard-bash.cases.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
hook=${1:-$here/../guard-bash.sh}
fails=0 n=0

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
home=$T/home repo=$T/home/dev/worktrees/repo
mkdir -p "$repo/sub" "$repo/a b" "$home/dev/worktrees/other" "$home/dev/worktrees-old" "$home/dev/other" "$repo/conf/.claude" "$repo/deep/a/.Claude"
ln -s ../../other "$repo/outlink"
ln -s sub "$repo/inlink"
ln -s conf/.claude "$repo/conflink"
ln -s . "$repo/uplink"
ln -s worktrees/repo/sub "$home/dev/inlink-from-outside"

run() { # run <PATH> <input>: sets got
  local out rc=0
  out=$(HOME=$home PATH=$1 "$BASH" -euo pipefail "$hook" 2>/dev/null <<<"$2") || rc=$?
  case $rc:$out in
    0:) got=none ;;
    2:*) got=deny ;;
    0:*) got=$(jq -er 'select(.hookSpecificOutput.hookEventName == "PreToolUse") | .hookSpecificOutput.permissionDecision' <<<"$out" 2>/dev/null) || got=error ;;
    *) got=error ;;
  esac
}

expect() { # expect <name> <want>
  n=$((n + 1))
  if [[ $got != "$2" ]]; then
    echo "FAIL $1: expected $2, got $got"
    fails=$((fails + 1))
  fi
}

input() { # input <command> [cwd]
  # Through stdin: Linux limits a single argument to 128 KiB.
  printf '%s' "$1" | jq -Rs --arg d "${2-$repo}" '{cwd: $d, tool_input: {command: .}}'
}

while IFS=$'\t' read -r want cmd; do
  [[ -z $want || $want == \#* ]] && continue
  cmd=${cmd//'\n'/$'\n'}
  run "$PATH" "$(input "${cmd//@H@/$home}")"
  expect "$cmd" "$want"
done <"$here/guard-bash.cases"

run "$PATH" "$(input 'rm f' "$home/dev")"
expect "relative path, cwd outside" ask
run "$PATH" "$(input 'rm repo/f' "$home/dev/worktrees")"
expect "relative path, cwd is the worktrees directory" allow
run "$PATH" "$(input 'rm f' "$repo/outlink")"
expect "relative path, cwd is a link to the outside" ask
run "$PATH" "$(input 'rm -r f' "$home/dev/worktrees/gone")"
expect "cwd does not exist" ask
if [[ -e $home/DEV ]]; then
  run "$PATH" "$(input 'rm -r ../REPO')"
  expect "working directory in another case" ask
fi

# Too long to parse: asks at once.
long=$(printf '%200000s' "" | tr ' ' x)
SECONDS=0
run "$PATH" "$(input "git commit -m \"rm $long\"")"
expect "very long text" ask
((SECONDS < 5)) || expect "very long text: ${SECONDS} s" "less than 5 s"
long=$(printf '%9000s' "" | tr ' ' x)
run "$PATH" "$(input "git commit -m \"rm $long\"")"
expect "long text below the limit" none

run "$PATH" "$(input 'rm f' "")"
expect "empty cwd" ask
run "$PATH" '{"tool_input": {"command": "rm f"}}'
expect "no cwd" ask
run "$PATH" '{"tool_input": {"command": "ls"}}'
expect "no cwd and no rm" none
run "$PATH" '{"tool_input": {"command": "rm f"'
expect "bad JSON" deny
run "$PATH" ''
expect "no input" deny

# A PATH without one of the tools the hook calls.
for tool in find jq realpath; do
  mkdir "$T/no-$tool"
  for other in cat find grep jq realpath timeout; do
    [[ $other == "$tool" ]] || ln -s "$(type -P "$other")" "$T/no-$tool/$other"
  done
done
run "$T/no-jq" "$(input 'rm f')"
expect "no jq" deny
run "$T/no-find" "$(input 'rm -r sub')"
expect "no find" ask
run "$T/no-realpath" "$(input 'rm f')"
expect "no realpath" ask
printf '#!/bin/sh\nexit 1\n' >"$T/no-realpath/realpath"
chmod +x "$T/no-realpath/realpath"
run "$T/no-realpath" "$(input 'rm f')"
expect "realpath fails" ask

mv "$home/dev/worktrees" "$home/dev/gone"
run "$PATH" "$(input 'rm ~/dev/worktrees/f' "$home")"
expect "no worktrees directory" ask

echo "$n cases, $fails failed"
((n > 0 && fails == 0))
