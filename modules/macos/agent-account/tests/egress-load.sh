#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/egress-load.sh — runs egress-load.sh against a fake pfctl and pkill.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
loaded='block return out quick on ! lo0 proto tcp all user = 551
block return out quick on ! lo0 proto udp all user = 551'

setup() { # the state after a boot: pf off, no rule
  T=$(mktemp -d)
  mkdir "$T/bin"
  cat >"$T/bin/pfctl" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
  "-a com.apple/000-agent-egress -f -") cat >"$F/sent"; [ ! -e "$F/load_fails" ] || { echo busy >&2; exit 1; }; cp "$F/lists" "$F/anchor" ;;
  "-a com.apple/000-agent-egress -s rules") [ ! -e "$F/list_fails" ] && cat "$F/anchor" ;;
  "-s rules") cat "$F/main" ;;
  "-s info") echo "Status: $(cat "$F/status")" ;;
  -E) [ ! -e "$F/enable_fails" ] && echo Enabled >"$F/status" ;;
  *) exit 64 ;;
esac
FAKE
  # Also notes whether the login was still open.
  cat >"$T/bin/pkill" <<'FAKE'
#!/usr/bin/env bash
echo "$* marker=$([ -e "$F/loaded" ] && echo yes || echo no)" >>"$F/killed"
exit "$(cat "$F/pkill_rc")"
FAKE
  chmod +x "$T/bin/"*
  echo "$loaded" >"$T/lists"
  : >"$T/anchor"
  printf 'scrub-anchor "com.apple/*" all fragment reassemble\nanchor "com.apple/*" all\n' >"$T/main"
  echo Disabled >"$T/status"
  echo 0 >"$T/pkill_rc"
}
standing() { setup; echo "$loaded" >"$T/anchor"; echo Enabled >"$T/status"; touch -d '2 minutes ago' "$T/loaded"; }

expect() { # expect <name> <walled|open> <pattern in the log, "" = silent>
  cases=$((cases + 1))
  local bad="" rc=0 want=0
  env -i PATH="$T/bin:$PATH" F="$T" PFCTL="$T/bin/pfctl" PKILL="$T/bin/pkill" ANCHOR=com.apple/000-agent-egress AGENT_UID=551 LOADED_FILE="$T/loaded" \
    bash -euo pipefail <(cat "$here/../../pf-allowlist/pf.sh" "$here/../egress-load.sh") >"$T/out" 2>"${LOG:-$T/out}" || rc=$?
  if [ "$2" = open ]; then
    want=1
    [ ! -e "$T/loaded" ] || bad="marker left"
    [ "$(cat "$T/killed" 2>/dev/null)" = "-KILL -U 551 marker=no" ] || bad="$bad; killed: $(cat "$T/killed" 2>/dev/null)"
  else
    [ -n "$(find "$T/loaded" -mmin -1 2>/dev/null)" ] || bad="marker not renewed"
    [ ! -e "$T/killed" ] || bad="$bad; killed"
  fi
  [ "$rc" = "$want" ] || bad="$bad; rc=$rc (want $want)"
  [ "$(cat "$T/sent")" = "block return out quick on ! lo0 proto { tcp udp } all user 551" ] || bad="$bad; sent: $(cat "$T/sent")"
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

setup; touch "$T/load_fails"; expect "load fails at boot" open "open network: pf is off"
standing; : >"$T/anchor"; touch "$T/load_fails"; expect "load fails after a flush" open "open network: no tcp rule"
setup; touch "$T/enable_fails"; expect "pf cannot be switched on" open "open network: pf is off"
standing; echo 'pass all' >"$T/main"; expect "main rules without the com.apple anchors" open "main rules do not use com.apple"
standing; echo 'scrub-anchor "com.apple/*" all' >"$T/main"; expect "only the scrub anchor left" open "main rules do not use com.apple"
standing; touch "$T/list_fails"; expect "pfctl lists nothing" open "does not list its rules"
standing; head -1 <<<"$loaded" >"$T/lists"; expect "udp rule missing" open "no udp rule"
standing; sed 's/551/5510/' <<<"$loaded" >"$T/lists"; expect "rule for another uid" open "no tcp rule"
standing; sed 's/! //' <<<"$loaded" >"$T/lists"; expect "rule for loopback instead" open "no tcp rule"
setup; touch "$T/load_fails"; echo 1 >"$T/pkill_rc"; expect "nothing to end" open "open network"
setup; touch "$T/load_fails"; echo 3 >"$T/pkill_rc"; expect "pkill fails: logged" open "pkill failed"

# Nothing can be written to the log: the rule and the way out must not depend on it.
standing; : >"$T/anchor"; LOG=/dev/full expect "log full, rule was flushed: back" walled ""
standing; : >"$T/anchor"; touch "$T/load_fails"; LOG=/dev/full expect "log full, load fails" open ""
setup; echo 3 >"$T/pkill_rc"; touch "$T/enable_fails"; LOG=/dev/full expect "log full, pf stays off, pkill fails" open ""

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
