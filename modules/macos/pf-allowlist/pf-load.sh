# `<name>-pf-load`: loads the pf anchor of one port from its host-local allowlist; a missing, unsafe or empty file leaves loopback only. Runs after clients.sh and pf.sh.

table=""
if [ ${#clients[@]} -gt 0 ]; then
  table=$(printf '%s, ' "${clients[@]}")
  table=${table%, }
fi

rules="table <$TABLE> const { $table }
pass in quick on lo0 proto tcp to port $PORT
pass in quick proto tcp from <$TABLE> to port $PORT
block return in quick proto tcp to port $PORT
"

until load_anchor "$rules"; do
  tries=$((tries - 1))
  if [ "$tries" -le 0 ]; then
    # The rules may be gone: what checks this marker closes its port.
    rm -f "$LOADED_FILE" || log "$LOADED_FILE not removed"
    log "$load_error"
    exit 1
  fi
  pause
done
if [ "$(cat "$LOADED_FILE" 2>/dev/null)" != "${#clients[@]}" ]; then
  # Only when the result changes: this runs every 5 minutes, so the log stays small.
  for w in "${warnings[@]}"; do log "$w"; done
  log "loaded $ANCHOR with ${#clients[@]} client entries${clients[*]:+: ${clients[*]}}"
fi
echo "${#clients[@]}" >"$LOADED_FILE"
