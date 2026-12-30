# `agent-egress-load`: refuses all outgoing TCP and UDP of one account except TCP to a few loopback ports. Only the rules that pf lists afterwards counts; without it no login and no process of the account. Runs after pf.sh.

why=""
walled() { # sets why when the rule does not stand
  local info main rules lo0 proto
  if ! { info=$("$PFCTL" -s info 2>/dev/null) && main=$("$PFCTL" -s rules 2>/dev/null) && rules=$("$PFCTL" -a "$ANCHOR" -s rules 2>/dev/null) &&
    lo0=$("$PFCTL" -v -s Interfaces -i lo0 2>/dev/null); }; then
    why="pfctl does not list its rules"
    return 1
  fi
  grep -q '^Status: Enabled' <<<"$info" || { why="pf is off"; return 1; }
  grep -q '^anchor "com\.apple/\*"' <<<"$main" || { why="pf's main rules do not use com.apple/*"; return 1; }
  for proto in tcp udp; do
    grep -qx "block return out quick on ! lo0 proto $proto all user = $AGENT_UID *" <<<"$rules" || { why="no $proto rule in $ANCHOR"; return 1; }
  done
  # "lo0 (skip)": pf does not look at loopback at all.
  grep -qx 'lo0 *' <<<"$lo0" || { why="pf skips lo0 or does not list it"; return 1; }
  grep -qx "block return out quick on lo0 proto udp all user = $AGENT_UID *" <<<"$rules" || { why="no loopback udp rule in $ANCHOR"; return 1; }
  grep -qx "block return out quick on lo0 proto tcp from any to any port $FIRST_PORT <> $LAST_PORT user = $AGENT_UID flags S/SA *" <<<"$rules" ||
    { why="no loopback tcp rule in $ANCHOR"; return 1; }
}

if [ -e "$LOADED_FILE" ] && ! walled; then
  log "uid $AGENT_UID had open network since the last run at most: $why"
fi

# On lo0 only the start of a connection, so that answers of the account's own servers pass; "<>" is outside of the range.
rules="block return out quick on ! lo0 proto { tcp udp } all user $AGENT_UID
block return out quick on lo0 proto udp all user $AGENT_UID
block return out quick on lo0 proto tcp from any to any port $FIRST_PORT <> $LAST_PORT user $AGENT_UID flags S/SA
"
# A failed load leaves the old rules in place, so what stands decides.
load_anchor "$rules" || log "$load_error"

shut_out() {
  local removed=0 ended=0
  rm -f "$LOADED_FILE" || removed=$?
  "$PKILL" -KILL -U "$AGENT_UID" || ended=$?
  [ "$removed" = 0 ] || log "$LOADED_FILE not removed: logins pass until it is too old"
  [ "$ended" -le 1 ] || log "pkill failed"
}

first=yes
until walled; do
  # Before any pause, and again after each: a login accepted just before the marker went may start late.
  shut_out
  [ -z "$first" ] || log "uid $AGENT_UID has open network: $why. Closing its login, ending its processes"
  first=""
  tries=$((tries - 1))
  [ "$tries" -gt 0 ] || { log "gave up until the next run: $why${load_error:+; $load_error}"; exit 1; }
  pause
  load_anchor "$rules" || true
done
[ -e "$LOADED_FILE" ] || log "loaded $ANCHOR for uid $AGENT_UID"
touch "$LOADED_FILE"
