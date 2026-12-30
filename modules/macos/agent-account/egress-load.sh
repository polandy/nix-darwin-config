# `agent-egress-load`: refuses all outgoing TCP and UDP of one account except on loopback. Only the rule that pf lists afterwards counts; without it no login and no process of the account. Runs after pf.sh.

why=""
walled() { # sets why when the rule does not stand
  local info main rules proto
  if ! { info=$("$PFCTL" -s info 2>/dev/null) && main=$("$PFCTL" -s rules 2>/dev/null) && rules=$("$PFCTL" -a "$ANCHOR" -s rules 2>/dev/null); }; then
    why="pfctl does not list its rules"
    return 1
  fi
  grep -q '^Status: Enabled' <<<"$info" || { why="pf is off"; return 1; }
  grep -q '^anchor "com\.apple/\*"' <<<"$main" || { why="pf's main rules do not use com.apple/*"; return 1; }
  for proto in tcp udp; do
    grep -qx "block return out quick on ! lo0 proto $proto all user = $AGENT_UID *" <<<"$rules" || { why="no $proto rule in $ANCHOR"; return 1; }
  done
}

if [ -e "$LOADED_FILE" ] && ! walled; then
  log "uid $AGENT_UID had open network since the last run at most: $why"
fi

# A failed load leaves the old rules in place, so what stands decides.
load_anchor "block return out quick on ! lo0 proto { tcp udp } all user $AGENT_UID
" || true

if ! walled; then
  rm -f "$LOADED_FILE"
  log "uid $AGENT_UID has open network: $why. No login; ending its processes"
  "$PKILL" -KILL -U "$AGENT_UID" || [ $? = 1 ] || log "pkill failed"
  exit 1
fi
[ -e "$LOADED_FILE" ] || log "loaded $ANCHOR for uid $AGENT_UID"
touch "$LOADED_FILE"
