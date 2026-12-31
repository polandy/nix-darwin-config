#!/usr/bin/env bash
# Usage: modules/macos/worker-host/tests/colima.sh — runs colima-run.sh and colima-prune.sh against a fake colima, limactl and docker.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
ROOT=$(mktemp -d)
trap 'rm -rf "$ROOT"' EXIT

fake() { # fake <name> <body>
  printf '#!/usr/bin/env bash\n%s\n' "$2" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}

setup() {
  T=$(mktemp -d "$ROOT/XXXXXX")
  mkdir -p "$T/bin" "$T/home"
  echo "cpu: 10" >"$T/colima.yaml"
  echo "portForwards: []" >"$T/override.yaml"
  # shellcheck disable=SC2016 # expands in the fake
  fake colima 'echo "colima $*" >>"$F/calls"
case "$1" in
  start) cp "$COLIMA_HOME/default/colima.yaml" "$COLIMA_HOME/_lima/_config/override.yaml" "$F/" && [ ! -e "$F/start_fails" ] && touch "$F/up" ;;
  stop) [ -e "$F/stop_hangs" ] && rm "$F/stop_hangs" && exec sleep 30
    [ ! -e "$F/stop_fails" ] && rm -f "$F/up" ;;
esac'
  # shellcheck disable=SC2016
  fake limactl 'case "$1" in
  list) if [ -e "$F/broken" ]; then echo Broken; elif [ -e "$F/up" ]; then echo Running; else echo Stopped; fi ;;
  stop) echo "limactl $*" >>"$F/calls"; rm -f "$F/up" "$F/broken" ;;
esac'
  # shellcheck disable=SC2016
  fake docker 'echo "docker $*" >>"$F/calls"; [ ! -e "$F/docker_down" ]'
  # shellcheck disable=SC2016
  fake log-rotate 'echo "log-rotate $*" >>"$F/calls"'
}

run_env() { # replaces the shell, so $! is the script itself; call it in a subshell
  exec env -i ${HOOK:+BASH_ENV="$HOOK"} PATH="$T/bin:$PATH" F="$T" HOME="$T/home" COLIMA_HOME="$T/home/.colima" PROFILE=default INSTANCE=colima \
    COLIMA_CONFIG="$T/colima.yaml" LIMA_OVERRIDE="$T/override.yaml" MOUNTS="$T/home/dev:$T/home/.worktrees" LOG_FILE="$T/log" \
    POLL_SECONDS=0.1 MAX_MISSES=3 PROBE_SECONDS=5 START_SECONDS=5 STOP_SECONDS=5 KEEP_HOURS=168 \
    bash -euo pipefail "$@" >"$T/out" 2>&1
}

# Runs until the job ends by itself, or until it reports "running" (or $WHEN) and gets the signal.
run_job() { # run_job [signal]
  run_env "$here/../colima-run.sh" &
  local env_pid=$!
  if [ -n "${1:-}" ]; then
    until grep -qE "${WHEN:-running$}" "$T/out" 2>/dev/null; do
      kill -0 "$env_pid" 2>/dev/null || break
      sleep 0.05
    done
    sleep 0.3
    kill "-$1" "$env_pid"
  fi
  wait "$env_pid"
  echo $? >"$T/rc"
}

expect() { # expect <name> <rc> <calls, in this order>
  cases=$((cases + 1))
  local name=$1 want=$2 rc got
  rc=$(cat "$T/rc")
  got=$(grep -vE '^(log-rotate|docker --host)' "$T/calls" | sed 's/ --profile default//' | paste -sd, -)
  if [ "$rc" != "$want" ] || [ "$got" != "$3" ]; then
    echo "FAIL $name: rc=$rc (want $want), calls: $got (want $3), output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
}

start="colima start --save-config=false"

setup; run_job TERM
expect "stops cleanly on SIGTERM" 0 "$start,colima stop"
[ -e "$T/up" ] && { echo "FAIL the VM still runs"; fails=$((fails + 1)); }
{ cmp -s "$T/home/.colima/default/colima.yaml" "$T/colima.yaml" && cmp -s "$T/home/.colima/_lima/_config/override.yaml" "$T/override.yaml" && [ -d "$T/home/.worktrees" ]; } ||
  { echo "FAIL settings or mounts not in place"; fails=$((fails + 1)); }
grep -q "log-rotate $T/log" "$T/calls" || { echo "FAIL the log is not rotated"; fails=$((fails + 1)); }

setup; touch "$T/up"; run_job TERM
expect "restarts a VM that outlived its job" 0 "colima stop,$start,colima stop"

setup; touch "$T/up" "$T/stop_hangs"; WHEN="stopping it" run_job TERM
expect "a signal interrupts the stop of an old VM" 0 "colima stop,colima stop"

# `misses=0` runs right after the probe's `wait`; a builtin such as `kill` there, outside $(), would hide the bug.
setup
# shellcheck disable=SC2016 # expands in the script
echo 'trap '\''[[ $BASH_COMMAND != misses=0 || -z ${misses:-} ]] || x=$(kill -TERM $$)'\'' DEBUG' >"$T/hook"
# shellcheck disable=SC2016
fake docker '[ ! -e "$F/asked" ] && touch "$F/asked"' # answers once, so the job ends even without the signal
HOOK="$T/hook" run_job
expect "a signal right after a wait does not force the stop" 0 "$start,colima stop"

setup; touch "$T/start_fails"; run_job
[ "$(grep -E '^(log-rotate|colima start)' "$T/calls" | head -1)" = "log-rotate $T/log" ] ||
  { echo "FAIL the log is not rotated before the start"; fails=$((fails + 1)); }

setup; touch "$T/stop_fails"; run_job TERM
expect "forces a stop that fails" 0 "$start,colima stop,limactl stop --force colima"

setup; touch "$T/broken" "$T/stop_fails" "$T/docker_down"; run_job
expect "clears a broken VM before the start" 1 "colima stop,limactl stop --force colima,$start,colima stop,limactl stop --force colima"

setup; touch "$T/start_fails"; run_job
expect "cleans up after a failed start" 1 "$start,limactl stop --force colima"

setup; touch "$T/docker_down"; run_job
expect "stops the VM when Docker stops answering" 1 "$start,colima stop"

setup; (run_env "$here/../colima-prune.sh"); echo $? >"$T/rc"
expect "prunes by age and never volumes" 0 "docker builder prune --all --force --filter until=168h,docker image prune --all --force --filter until=168h,colima ssh -- sudo fstrim /var/lib/docker"

setup; touch "$T/docker_down"; (run_env "$here/../colima-prune.sh"); echo $? >"$T/rc"
expect "prune fails without Docker" 1 "docker builder prune --all --force --filter until=168h"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
