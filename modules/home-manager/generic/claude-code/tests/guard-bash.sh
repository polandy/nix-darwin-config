#!/usr/bin/env bash
# Usage: modules/home-manager/generic/claude-code/tests/guard-bash.sh — runs the guard hook against guard-bash.cases.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 n=0

while IFS=$'\t' read -r want cmd; do
  [[ -z $want || $want == \#* ]] && continue
  cmd=${cmd//'\n'/$'\n'}
  jq -n --arg c "$cmd" '{tool_input: {command: $c}}' |
    bash -euo pipefail "$here/../guard-bash.sh" 2>/dev/null
  case $? in
    0) got=allow ;;
    2) got=deny ;;
    *) got=error ;;
  esac
  n=$((n + 1))
  if [[ $got != "$want" ]]; then
    echo "FAIL $cmd: expected $want, got $got"
    fails=$((fails + 1))
  fi
done <"$here/guard-bash.cases"

echo "$n cases, $fails failed"
((n > 0 && fails == 0))
