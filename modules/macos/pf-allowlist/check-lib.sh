# For the health checks of services behind this allowlist, put in front by their Nix modules: result lines, waiting, and the allowlist itself.

failed=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() {
  printf '  \033[31mFAIL\033[0m  %s\n' "$1"
  [ -n "${2:-}" ] && printf '        -> %s\n' "$2"
  failed=1
}

wait_until() {
  local waited=0
  while ! "$@"; do
    [ "$waited" -ge "$WAIT_SECONDS" ] && return 1
    "$SLEEP" 2
    waited=$((waited + 2))
  done
}

# shellcheck disable=SC2329 # called through wait_until
pf_idle() {
  local job
  job=$("$LAUNCHCTL" print "$PF_JOB" 2>/dev/null || true)
  ! grep -q 'state = running' <<<"$job"
}

check_allowlist() {
  local clients log="/var/log/${PF_JOB##*.}.log"
  wait_until pf_idle || fail "pf loader still running after ${WAIT_SECONDS}s" "cat $log"
  if [ -f "$PF_LOADED_FILE" ] && [ $(($(date +%s) - $(stat -c %Y "$PF_LOADED_FILE"))) -lt 600 ]; then
    clients=$(cat "$PF_LOADED_FILE")
    if [ "${clients:-0}" -gt 0 ]; then
      pass "pf allowlist loaded: $clients client entries (last $(date -r "$PF_LOADED_FILE" +%H:%M))"
    else
      fail "pf allowlist loaded without clients: loopback only" "check $CLIENTS_FILE and $log"
    fi
  else
    fail "pf allowlist not loaded in the last 10 minutes" "cat $log; sudo launchctl kickstart $PF_JOB"
  fi
}

