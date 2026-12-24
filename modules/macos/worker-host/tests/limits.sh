#!/usr/bin/env bash
# Usage: tests/limits.sh <set-environment> <claude wrapper> <niceness> — on macOS, with go and node on the PATH: the worker's PATH and limits take effect there.
set -euo pipefail
set_environment=$1 wrapper=$2 niceness=$3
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
# shellcheck disable=SC2016 # expands in the inner shell
expect "another account gets its own directories" /Users/worker/.local/share/worker-host/bin:/Users/worker/.local/share/mise/shims \
  "$(env -i HOME=/Users/worker USER=worker /bin/bash -c '. "$1"; echo "$PATH"' _ "$set_environment" | cut -d: -f1,2)"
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

# The generated wrapper, with a stand-in for Claude Code whose child reports getpriority(2).
# nice adds to the caller's value, and GitHub's macOS runner starts at -10.
cat >"$work/claude" <<'EOF'
#!/bin/bash
/usr/bin/perl -e 'print getpriority(0, 0)'
echo " $*"
EOF
chmod +x "$work/claude"
sed "s|/opt/homebrew/bin/claude|$work/claude|" "$wrapper" >"$work/wrapper"
grep -q "$work/claude" "$work/wrapper" || { echo "FAIL the wrapper does not start /opt/homebrew/bin/claude"; fails=$((fails + 1)); }
base=$(/usr/bin/perl -e 'print getpriority(0, 0)')
expect "wrapper: child's priority (from $base) and arguments" "$((base + niceness)) -p a b" "$(bash "$work/wrapper" -p "a b")"

[ "$fails" = 0 ]
