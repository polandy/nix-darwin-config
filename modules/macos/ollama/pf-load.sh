# `ollama-pf-load`: loads the pf anchor from the host-local allowlist; a missing, unsafe or empty file leaves loopback only.

log() { echo "$(date) $*" >&2; }
# Runs every 5 minutes: allowlist warnings only when the result changes, so the log stays small.
warnings=()
warn() { warnings+=("$*"); }
ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$'

root_only() { [ "$(stat -c '%u' "$1")" = 0 ] && [ $((0$(stat -c '%a' "$1") & 022)) = 0 ]; }

clients=()
if [ ! -f "$CLIENTS_FILE" ]; then
  warn "$CLIENTS_FILE missing"
elif ! root_only "$CLIENTS_FILE" || ! root_only "$(dirname "$CLIENTS_FILE")"; then
  warn "$CLIENTS_FILE ignored: it and its directory must be owned by root and writable only by root"
else
  while read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line//[[:space:]]/}
    [ -z "$line" ] && continue
    if [[ $line =~ $ipv4 ]]; then
      clients+=("$line")
    else
      warn "$CLIENTS_FILE: skipped invalid entry '$line'"
    fi
  done <"$CLIENTS_FILE"
fi

table=""
if [ ${#clients[@]} -gt 0 ]; then
  table=$(printf '%s, ' "${clients[@]}")
  table=${table%, }
fi

rules="table <ollama_clients> const { $table }
pass in quick on lo0 proto tcp to port $PORT
pass in quick proto tcp from <ollama_clients> to port $PORT
block return in quick proto tcp to port $PORT
"

if ! out=$(printf '%s' "$rules" | "$PFCTL" -a "$ANCHOR" -f - 2>&1); then
  log "pfctl failed to load $ANCHOR: $out"
  exit 1
fi
if ! "$PFCTL" -s info 2>/dev/null | grep -q '^Status: Enabled'; then
  "$PFCTL" -E >/dev/null 2>&1 || {
    log "pfctl -E failed"
    exit 1
  }
fi
if [ "$(cat "$LOADED_FILE" 2>/dev/null)" != "${#clients[@]}" ]; then
  for w in "${warnings[@]}"; do log "$w"; done
  log "loaded $ANCHOR with ${#clients[@]} client entries${clients[*]:+: ${clients[*]}}"
fi
echo "${#clients[@]}" >"$LOADED_FILE"
