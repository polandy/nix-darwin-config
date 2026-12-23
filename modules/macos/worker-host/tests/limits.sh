#!/usr/bin/env bash
# Usage: tests/limits.sh <set-environment> — on macOS, with go and node on the PATH: the worker's PATH and limits take effect there.
set -euo pipefail
set_environment=$1
fails=0

expect() { # expect <name> <want> <got>
  if [ "$2" = "$3" ]; then
    echo "ok   $1: $3"
  else
    echo "FAIL $1: $3 (want $2)"
    fails=$((fails + 1))
  fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# As a non-interactive shell gets it: nothing inherited.
# shellcheck disable=SC2016 # expands in the inner shell
env -i HOME=/Users/andy USER=andy /bin/bash -c '. "$1"; echo "$PATH"; echo "$GOMAXPROCS $GOMEMLIMIT $VITEST_MAX_WORKERS"; echo "$NODE_OPTIONS"' _ "$set_environment" >"$work/env"
{ read -r path; read -r procs memory vitest; read -r node_options; } <"$work/env"

expect "PATH starts with" /Users/andy/.local/share/worker-host/bin:/Users/andy/.local/share/mise/shims "$(cut -d: -f1,2 <<<"$path")"
case ":$path:" in
  *:/run/current-system/sw/bin:*:/opt/homebrew/bin:*:/usr/bin:*) echo "ok   PATH: nix, Homebrew, macOS" ;;
  *) echo "FAIL PATH order: $path"; fails=$((fails + 1)) ;;
esac
expect "vitest workers" "$procs" "$vitest"

cat >"$work/main.go" <<'EOF'
package main

import (
	"fmt"
	"runtime"
	"runtime/debug"
)

func main() { fmt.Printf("%d %dMiB\n", runtime.GOMAXPROCS(0), debug.SetMemoryLimit(-1)>>20) }
EOF
expect "Go runtime" "$procs $memory" "$(GOMAXPROCS=$procs GOMEMLIMIT=$memory GOCACHE=$work/cache go run "$work/main.go")"

heap=$(NODE_OPTIONS=$node_options node -p 'Math.floor(v8.getHeapStatistics().heap_size_limit / 1048576)')
want=${node_options##*=}
# The reported limit includes the young generation, well below 512 MiB.
if [ "$heap" -ge "$want" ] && [ "$heap" -lt $((want + 512)) ]; then
  echo "ok   Node heap limit: $heap MiB"
else
  echo "FAIL Node heap limit: $heap MiB (want about $want)"
  fails=$((fails + 1))
fi

# getpriority(2), what the scheduler uses; ps only for the record.
# shellcheck disable=SC2016 # expands in the inner shell
/usr/bin/nice -n 10 /bin/bash -c '/bin/bash -c "/usr/bin/perl -e \"print getpriority(0, 0)\"; true"; echo; /bin/ps -o pid,ppid,nice,pri,comm -p $$,$PPID' >"$work/nice" 2>&1
cat "$work/nice"
expect "priority inherited by a child process" 10 "$(head -1 "$work/nice")"

[ "$fails" = 0 ]
