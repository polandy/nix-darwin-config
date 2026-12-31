#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/egress-load.sh — runs egress-load.sh against a fake pfctl, pkill, rm and sleep.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
loaded='block return out quick on ! lo0 proto tcp all user = 551
block return out quick on ! lo0 proto udp all user = 551
block return out quick on lo0 proto udp all user = 551
block return out quick on lo0 proto tcp from any to any port 47100 <> 47199 user = 551 flags S/SA'
sent='block return out quick on ! lo0 proto { tcp udp } all user 551
block return out quick on lo0 proto udp all user 551
block return out quick on lo0 proto tcp from any to any port 47100 <> 47199 user 551 flags S/SA'

setup() { # the state after a boot: pf off, no rule
  T=$(mktemp -d)
  mkdir "$T/bin"
  cat >"$T/bin/pfctl" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "-a com.apple/000-agent-egress -f -") cat >"$F/sent"; [ ! -e "$F/load_fails" ] || { echo busy >&2; exit 1; }
    # Fails as often as the file says.
    left=$(cat "$F/busy"); [ "$left" = 0 ] || { echo $((left - 1)) >"$F/busy"; echo busy >&2; exit 1; }; cp "$F/lists" "$F/anchor" ;;
  "-a com.apple/000-agent-egress -s rules") [ ! -e "$F/list_fails" ] && cat "$F/anchor" ;;
  "-s rules") cat "$F/main" ;;
  "-v -s Interfaces -i lo0") cat "$F/lo0" ;;
  "-s info") echo "Status: $(cat "$F/status")" ;;
  -E) [ ! -e "$F/enable_fails" ] && echo Enabled >"$F/status" ;;
  *) exit 64 ;;
esac
FAKE
  # Also notes whether the login was still open.
  cat >"$T/bin/pkill" <<'FAKE'
#!/usr/bin/env bash
echo "$* marker=$([ -e "$F/loaded" ] && echo yes || echo no)" >>"$F/events"
exit "$(cat "$F/pkill_rc")"
FAKE
  printf '#!/usr/bin/env bash\necho sleep >>"$F/events"\n' >"$T/bin/sleep"
  printf '#!/usr/bin/env bash\n[ ! -e "$F/rm_fails" ] || exit 1\nexec /bin/rm "$@"\n' >"$T/bin/rm"
  chmod +x "$T/bin/"*
  echo "$loaded" >"$T/lists"
  : >"$T/anchor"
  printf 'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\n' >"$T/main"
  printf 'lo0\n\tCleared:     Thu Jan  1 00:00:00 2026\n' >"$T/lo0"
  echo Disabled >"$T/status"
  echo 0 >"$T/pkill_rc"
  echo 0 >"$T/busy"
}
standing() { setup; echo "$loaded" >"$T/anchor"; echo Enabled >"$T/status"; touch -d '2 minutes ago' "$T/loaded"; }

rounds() { # rounds <n> <marker>: the kill comes before any pause and again after it
  local i
  for ((i = 0; i < $1; i++)); do
    [ "$i" = 0 ] || echo sleep
    echo "-KILL -U 551 marker=$2"
  done
}

expect() { # expect <name> <walled|open|late: walled after one retry> <pattern in the log, "" = silent>
  cases=$((cases + 1))
  local bad="" rc=0 want=0
  env -i PATH="$T/bin:$PATH" F="$T" PFCTL="$T/bin/pfctl" PKILL="$T/bin/pkill" ANCHOR=com.apple/000-agent-egress AGENT_UID=551 FIRST_PORT=47100 LAST_PORT=47199 LOADED_FILE="$T/loaded" \
    bash -euo pipefail <(cat "$here/../../pf-allowlist/pf.sh" "$here/../egress-load.sh") >"$T/out" 2>"${LOG:-$T/out}" || rc=$?
  if [ "$2" = open ]; then
    want=1
    local marker=no
    [ ! -e "$T/rm_fails" ] || marker=yes
    [ "$marker" = yes ] || [ ! -e "$T/loaded" ] || bad="marker left"
    [ "$(cat "$T/events" 2>/dev/null)" = "$(rounds 5 "$marker")" ] || bad="$bad; events: $(cat "$T/events" 2>/dev/null)"
  else
    [ -n "$(find "$T/loaded" -mmin -1 2>/dev/null)" ] || bad="marker not renewed"
    local events=""
    [ "$2" = walled ] || events=$(rounds 1 no; echo sleep)
    [ "$(cat "$T/events" 2>/dev/null)" = "$events" ] || bad="$bad; events: $(cat "$T/events" 2>/dev/null)"
  fi
  [ "$rc" = "$want" ] || bad="$bad; rc=$rc (want $want)"
  [ "$(cat "$T/sent")" = "$sent" ] || bad="$bad; sent: $(cat "$T/sent")"
  if [ -n "$3" ]; then grep -q -- "$3" "$T/out" || bad="$bad; no '$3'"; elif [ -s "$T/out" ]; then bad="$bad; not silent"; fi
  if [ -n "$bad" ]; then
    echo "FAIL $1: $bad, output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup; expect "boot: rule loaded, pf switched on" walled "loaded com.apple/000-agent-egress for uid 551"
standing; expect "unchanged: silent" walled ""
standing; echo Disabled >"$T/status"; expect "pf was switched off: back on and logged" walled "had open network.*pf is off"
standing; : >"$T/anchor"; expect "rule was flushed: back and logged" walled "had open network.*no tcp rule"
standing; touch "$T/load_fails"; expect "load fails, the old rule stands: logged" walled "failed to load .*busy"

setup; echo 1 >"$T/busy"; expect "busy at boot: shut out at once, then loaded by the same run" late "loaded com.apple/000-agent-egress for uid 551"
standing; : >"$T/anchor"; echo 1 >"$T/busy"; expect "busy after a flush: the same" late "open network: no tcp rule"
standing; echo 1 >"$T/busy"; expect "busy, the old rule stands: no pause, no kill" walled "failed to load .*busy"

setup; touch "$T/load_fails"; expect "load fails at boot" open "open network: pf is off"
standing; : >"$T/anchor"; touch "$T/load_fails"; expect "load fails after a flush" open "open network: no tcp rule"
setup; touch "$T/load_fails"; expect "... and the last line says why" open "gave up.*busy"
setup; touch "$T/enable_fails"; expect "pf cannot be switched on" open "open network: pf is off"
standing; echo 'pass all' >"$T/main"; expect "main rules without the com.apple anchors" open "main rules do not use com.apple"
standing; echo 'scrub-anchor "com.apple/*" all' >"$T/main"; expect "only the scrub anchor left" open "main rules do not use com.apple"
standing; touch "$T/list_fails"; expect "pfctl lists nothing" open "does not list its rules"
standing; sed 2d <<<"$loaded" >"$T/lists"; expect "udp rule missing" open "no udp rule"
standing; sed 's/551/5510/' <<<"$loaded" >"$T/lists"; expect "rule for another uid" open "no tcp rule"
standing; sed 3d <<<"$loaded" >"$T/lists"; expect "loopback udp rule missing" open "no loopback udp rule"
standing; sed 4d <<<"$loaded" >"$T/lists"; expect "loopback tcp rule missing" open "no loopback tcp rule"
standing; sed 's/47199/65535/' <<<"$loaded" >"$T/lists"; expect "loopback rule for other ports" open "no loopback tcp rule"
standing; sed 's/<>/></' <<<"$loaded" >"$T/lists"; expect "loopback rule turned round" open "no loopback tcp rule"
standing; echo 'lo0 (skip)' >"$T/lo0"; expect "pf skips loopback" open "pf skips lo0"
standing; : >"$T/lo0"; expect "pf does not list loopback" open "pf skips lo0"
standing; sed 's/! //' <<<"$loaded" >"$T/lists"; expect "rule for loopback instead" open "no tcp rule"
setup; touch "$T/load_fails"; echo 1 >"$T/pkill_rc"; expect "nothing to end" open "open network"
setup; touch "$T/load_fails"; echo 3 >"$T/pkill_rc"; expect "pkill fails: logged" open "pkill failed"

standing; : >"$T/anchor"; touch "$T/load_fails" "$T/rm_fails"; expect "marker cannot be removed: processes ended all the same" open "open network: no tcp rule"
standing; : >"$T/anchor"; touch "$T/load_fails" "$T/rm_fails"; expect "... and logged" open "loaded not removed"

# Nothing can be written to the log: the rule and the way out must not depend on it.
standing; : >"$T/anchor"; LOG=/dev/full expect "log full, rule was flushed: back" walled ""
standing; : >"$T/anchor"; touch "$T/load_fails"; LOG=/dev/full expect "log full, load fails" open ""
setup; echo 3 >"$T/pkill_rc"; touch "$T/enable_fails"; LOG=/dev/full expect "log full, pf stays off, pkill fails" open ""

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
