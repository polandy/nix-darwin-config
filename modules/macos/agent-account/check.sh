# `agent-account-check`: does the agent's account reach loopback only, and everyone else what they did before (docs/user/ammi.md)? Changes nothing; run by an administrator.

usage() {
  echo "usage: agent-account-check --lan <ip>:<port> --dns <ip> --internet <ip>:<port>   (each repeatable; IPv6 as [ip]:port)" >&2
  exit 2
}

failed=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; failed=1; }
warn() { printf '  \033[33mwarn\033[0m  %s\n' "$1"; }

# Addresses only: a name would go through the system's resolver.
address='^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|\[[0-9a-fA-F:.]+\]):[0-9]+$'
lan=() dns=() internet=()
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || usage
  case $1 in
  --lan | --internet) [[ $2 =~ $address ]] || usage ;;
  --dns) [[ $2 =~ ^[0-9a-fA-F:.]+$ ]] || usage ;;
  esac
  case $1 in
  --lan) lan+=("$2") ;;
  --internet) internet+=("$2") ;;
  --dns) dns+=("$2") ;;
  *) usage ;;
  esac
  shift 2
done
[ "${#lan[@]}" -gt 0 ] && [ "${#dns[@]}" -gt 0 ] && [ "${#internet[@]}" -gt 0 ] || usage

me=$(id -un)
read -ra others <<<"$OTHERS"
[ "$me" = "${others[0]}" ] || { echo "run it as ${others[0]}, without sudo" >&2; exit 2; }
# The other accounts cannot enter this directory.
cd /
"$SUDO" -v

as() { # as <account> <command>...
  local who=$1
  shift
  if [ "$who" = "$me" ]; then "$@"; else "$SUDO" -u "$who" "$@"; fi
}

# Probes: 0 answered, 1 refused or no answer, 2 the probe itself did not run.
tcp() { # tcp <account> <address>
  local host=${2%:*} rc=0
  host=${host#[}
  as "$1" "$NC" -z -G 5 -w 5 "${host%]}" "${2##*:}" >/dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || rc=2
  return "$rc"
}
# shellcheck disable=SC2329 # called through refused
query() { # query <account> <address> <dig option>; dig: 9 no answer, 10 cannot send
  local rc=0
  as "$1" "$DIG" +time=3 +tries=1 "$3" "@$2" . NS >/dev/null 2>&1 || rc=$?
  case $rc in 0) ;; 9 | 10) rc=1 ;; *) rc=2 ;; esac
  return "$rc"
}

# shellcheck disable=SC2329 # called through refused
daemon() { # daemon <account>; its builds run as other users, which the rule does not match
  local out
  out=$(as "$1" "$NIX" --extra-experimental-features nix-command store info --store daemon 2>&1) && return 0
  # The daemon hangs up on an account it does not allow; why is only in its own log.
  [[ $out == *"cannot open connection to remote store 'daemon'"* ]] && return 1
  return 2
}

refused() { # refused <what> <probe> <argument>... : works elsewhere, not for the agent
  local what=$1 probe=$2 who rc=0
  shift 2
  for who in "${others[@]}"; do
    "$probe" "$who" "$@" || { fail "$what: no answer for $who either, so it proves nothing"; return; }
  done
  "$probe" "$AGENT" "$@" || rc=$?
  case $rc in
  0) fail "$what: $AGENT REACHES IT" ;;
  1) pass "$what: refused for $AGENT, works for ${others[*]}" ;;
  *) fail "$what: the probe did not run as $AGENT" ;;
  esac
}

echo "Account"
if [ "$(id -u "$AGENT" 2>/dev/null)" != "$AGENT_UID" ]; then
  fail "account $AGENT missing or not uid $AGENT_UID: just switch"
  exit 1
fi
if [[ $("$DSEDITGROUP" -o checkmember -m "$AGENT" admin 2>/dev/null || true) == no* ]]; then pass "no administrator"; else fail "$AGENT is an administrator, or macOS does not say"; fi
if [[ $("$SUDO" -l -U "$AGENT" 2>&1 || true) == *"not allowed to run sudo"* ]]; then pass "no sudo"; else fail "$AGENT may use sudo, or sudo does not say"; fi
if [ "$(stat -c '%U %a' "$AGENT_HOME" 2>/dev/null)" = "$AGENT 700" ]; then pass "$AGENT_HOME is closed to others"; else fail "$AGENT_HOME is not mode 700 of $AGENT: just switch"; fi
if [[ $(as "$AGENT" "$CRONTAB" -l 2>&1 || true) == *"not allowed"* ]]; then pass "no cron jobs"; else fail "$AGENT may use cron, whose jobs can run before the rule is loaded: just switch"; fi
if [[ $(as "$AGENT" "$AT" -l 2>&1 || true) == *"not have permission"* ]]; then pass "no at jobs"; else fail "$AGENT may use at, or at does not say: just switch"; fi

echo "Outgoing network"
if [ -n "$(find "$LOADED_FILE" -mmin -5 2>/dev/null)" ]; then pass "rule confirmed in the last 5 minutes"; else fail "rule not confirmed in the last 5 minutes: /var/log/agent-egress.log"; fi

# Also proves that sudo and nc work as the agent: otherwise every refusal below would be worthless.
probes=1
for target in 127.0.0.1:22 "[::1]:22"; do
  for who in "${others[@]}" "$AGENT"; do
    tcp "$who" "$target" || { fail "loopback $target does not answer $who"; probes=0; }
  done
done
if [ "$probes" = 1 ]; then
  pass "loopback works for $AGENT and ${others[*]}"
  for target in "${lan[@]}"; do refused "LAN $target" tcp "$target"; done
  for target in "${internet[@]}"; do refused "internet $target" tcp "$target"; done
  for target in "${dns[@]}"; do
    refused "DNS $target, UDP" query "$target" +notcp
    refused "DNS $target, TCP" query "$target" +tcp
  done
  refused "Nix daemon" daemon
  [[ "${lan[*]} ${internet[*]}" == *"["* ]] || warn "IPv6 not probed: no such target given"
else
  fail "LAN, DNS and internet not probed"
fi
warn "not covered by pf: ICMP, names looked up by the system, what other accounts' services do for $AGENT (docs/user/ammi.md)"

echo "Everyone else"
# Newer versions of sshd print AllowUsers, older ones allowusers.
for who in "${others[@]}"; do
  if grep -qix "allowusers $who" <<<"$("$SUDO" "$SSHD" -T -C "user=$who,host=x,addr=192.0.2.1" 2>/dev/null || true)"; then pass "sshd admits $who"; else fail "sshd does not admit $who"; fi
done
if [ -n "$MODEL_URL" ]; then
  if curl -fsS --max-time 5 "$MODEL_URL/api/version" >/dev/null 2>&1; then pass "model server answers on loopback"; else fail "model server does not answer on $MODEL_URL"; fi
fi
if [ -n "$MODEL_LOADED_FILE" ]; then
  if [ -n "$(find "$MODEL_LOADED_FILE" -mmin -10 2>/dev/null)" ] && [ "$(cat "$MODEL_LOADED_FILE")" -gt 0 ]; then
    pass "model server's allowlist loaded: $(cat "$MODEL_LOADED_FILE") client entries"
  else
    fail "model server's allowlist not loaded in the last 10 minutes, or empty"
  fi
fi
echo "Only another machine can show: a new ssh login here${MODEL_URL:+, and curl http://<this Mac>:${MODEL_URL##*:}/api/version from a listed client}"

exit "$failed"
