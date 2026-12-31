# `colima-run`: launchd's job for the Docker VM (docs/user/ammi.md); starts it, watches it, stops it on SIGTERM. Settings come from my.workerHost.containers via runtimeEnv.

child=""

log() { printf '%s colima-run: %s\n' "$(date '+%F %T')" "$1"; }

# In the background, so a signal interrupts it.
interruptible() {
  "$@" &
  child=$!
  wait "$child"
}

# Not `colima stop --force`: it asks the VM first and hangs when that is dead.
force_stop() {
  interruptible timeout "$STOP_SECONDS" limactl stop --force "$INSTANCE" || log "forced stop failed"
}

# Interruptible too: a SIGTERM during a stop starts it over, so the exit takes two STOP_SECONDS at most, within launchd's limit.
stop_vm() {
  interruptible timeout "$STOP_SECONDS" colima stop --profile "$PROFILE" || force_stop
}

# shellcheck disable=SC2329 # called by the trap
on_signal() {
  trap '' TERM INT
  log "stopping"
  # A signal that arrived just after a `wait` makes the next one return at once; this one takes that.
  : & wait "$!" || true
  [ -z "$child" ] || kill "$child" 2>/dev/null || true
  stop_vm
  log "stopped"
  exit 0
}

docker_answers() {
  interruptible timeout "$PROBE_SECONDS" docker --host "unix://$COLIMA_HOME/$PROFILE/docker.sock" version --format '{{.Server.Version}}' >/dev/null 2>&1
}

IFS=: read -ra dirs <<<"$MOUNTS"
mkdir -p "${dirs[@]}" "$COLIMA_HOME/$PROFILE" "$COLIMA_HOME/_lima/_config"
trap on_signal TERM INT

# A VM that outlived its job still has the old settings.
state=$(timeout "$PROBE_SECONDS" limactl list --format '{{.Status}}' "$INSTANCE" 2>/dev/null || true)
if [ -n "$state" ] && [ "$state" != Stopped ]; then
  log "an old VM is $state; stopping it"
  stop_vm
fi

# Copies: Colima writes into these directories, and the store is read-only.
install -m 600 "$COLIMA_CONFIG" "$COLIMA_HOME/$PROFILE/colima.yaml"
install -m 600 "$LIMA_OVERRIDE" "$COLIMA_HOME/_lima/_config/override.yaml"

# Also here: a start that keeps failing never reaches the loop below.
log-rotate "$LOG_FILE" || log "log rotation failed"
log "starting"
if ! interruptible timeout "$START_SECONDS" colima start --profile "$PROFILE" --save-config=false; then
  log "start failed; cleaning up, launchd tries again"
  force_stop
  exit 1
fi
log "running"

misses=0
while [ "$misses" -lt "$MAX_MISSES" ]; do
  log-rotate "$LOG_FILE" || log "log rotation failed"
  interruptible sleep "$POLL_SECONDS"
  if docker_answers; then misses=0; else misses=$((misses + 1)); fi
done

log "Docker does not answer; stopping the VM, launchd starts it again"
stop_vm
exit 1
