#!/usr/bin/env bash
# Usage: modules/macos/worker-host/tests/go-cache-limit.sh — runs go-cache-limit.sh against a fake go, du and pgrep.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

fake() { # fake <name> <body>
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}

setup() { # setup <size in GiB>
  T=$(mktemp -d "$ROOT/XXXXXX")
  mkdir -p "$T/bin" "$T/cache"
  : >"$T/calls"
  echo "$T/cache" >"$T/gocache"
  echo $(($1 * 1024 * 1024)) >"$T/size"
  # shellcheck disable=SC2016 # expands in the fake
  fake go 'case "$1" in
  env) [ ! -e "$F/env_fails" ] && cat "$F/gocache" ;;
  clean) echo "go $* in $GOCACHE" >>"$F/calls"; [ ! -e "$F/clean_fails" ] && echo 0 >"$F/size" ;;
esac'
  # shellcheck disable=SC2016
  fake du 'echo "du $*" >>"$F/calls"; [ -e "$F/du_fails" ] && { echo "du: denied" >&2; exit 1; }
printf "%s\t%s\n" "$(cat "$F/size")" "$2"'
  # shellcheck disable=SC2016
  fake pgrep 'echo "pgrep $*" >>"$F/calls"; [ -e "$F/pgrep_fails" ] && exit 2; [ -e "$F/building" ]'
}

run() {
  env -i PATH="$T/bin:$PATH" F="$T" HOME="$T" PGREP=pgrep LIMIT_GB=60 \
    bash -euo pipefail "$here/../go-cache-limit.sh" >"$T/out" 2>&1
  echo $? >"$T/rc"
}

expect() { # expect <name> <rc> <cleans> <pattern in the output>
  cases=$((cases + 1))
  local rc cleans
  rc=$(cat "$T/rc")
  cleans=$(grep -c '^go clean' "$T/calls")
  if [ "$rc" != "$2" ] || [ "$cleans" != "$3" ] || ! grep -qE "$4" "$T/out"; then
    echo "FAIL $1: rc=$rc (want $2), cleans=$cleans (want $3), want /$4/ in:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
}

setup 10; run
expect "below the limit does nothing" 0 0 '10\.0 GiB, limit 60 GiB'

setup 60; run
expect "at the limit does nothing" 0 0 '60\.0 GiB'

setup 500; run
expect "above the limit cleans and logs both sizes" 0 1 'emptied: 500\.0 GiB -> 0\.0 GiB'
grep -qx "go clean -cache in $T/cache" "$T/calls" || { echo "FAIL cleans something else"; fails=$((fails + 1)); }
grep -qx "pgrep -u $(id -u) -x go|compile|link" "$T/calls" || { echo "FAIL looks for other processes"; fails=$((fails + 1)); }

setup 500; touch "$T/building"; run
expect "skips while a build runs" 0 0 'skipped'

setup 500; touch "$T/pgrep_fails"; run
expect "pgrep failing deletes nothing" 1 0 'pgrep failed'

setup 500; touch "$T/clean_fails"; run
expect "go clean failing is reported" 1 1 'go clean -cache failed'

setup 500; touch "$T/du_fails"; run
expect "du failing is reported" 1 0 'du failed'

setup 500; touch "$T/env_fails"; run
expect "go env failing is reported" 1 0 'go env GOCACHE failed'

for value in "" off; do
  setup 500; echo "$value" >"$T/gocache"; run
  expect "refuses GOCACHE='$value'" 1 0 "refusing GOCACHE='$value'"
  grep -q '^du' "$T/calls" && { echo "FAIL du runs on GOCACHE='$value'"; fails=$((fails + 1)); }
done

setup 500; rmdir "$T/cache"; run
expect "no cache yet" 0 0 'does not exist'

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
