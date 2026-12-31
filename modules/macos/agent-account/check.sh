# `agent-account-check`: does the agent's account reach only the proxy and the model server, and everyone else what they did before (docs/user/ammi.md)? Changes nothing; run by an administrator.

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

# curl <account> <option>... <url>: prints what -w asks for; -q because the agent can write its own ~/.curlrc.
http() { as "$1" "$CURL" -q -s -o /dev/null --max-time 15 "${@:2}" 2>/dev/null; }
# shellcheck disable=SC2329 # called through refused
direct() { # direct <account> <url>; curl: 7 refused, 28 no answer in time
  local rc=0
  http "$1" --noproxy '*' "$2" || rc=$?
  case $rc in 0) ;; 7 | 28) rc=1 ;; *) rc=2 ;; esac
  return "$rc"
}

by_proxy() { # by_proxy <what> <curl variable> <status> <url>: the proxy itself refuses the agent
  local got
  got=$(http "$AGENT" --proxy "http://$PROXY" -w "%{$2}" "$4" || true)
  if [ "$got" = "$3" ]; then pass "$1: refused by the proxy"; else fail "$1: the proxy answers '$got' instead of $3"; fi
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

loaded() { [ -n "$(find "$1" -mmin -10 2>/dev/null)" ] && [ "$(cat "$1")" -gt 0 ]; } # loaded <marker of a pf job>
allowlist() { # allowlist <whose> <marker>
  if loaded "$2"; then
    pass "$1's allowlist loaded: $(cat "$2") client entries"
  else
    fail "$1's allowlist not loaded in the last 10 minutes, or empty"
  fi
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
if [ -n "$(find "$LOADED_FILE" -mmin -5 2>/dev/null)" ]; then pass "rules confirmed in the last 5 minutes"; else fail "rules not confirmed in the last 5 minutes: /var/log/agent-egress.log"; fi

# Also proves that sudo and nc work as the agent: otherwise every refusal below would be worthless.
probes=1
for who in "${others[@]}" "$AGENT"; do
  tcp "$who" "$PROXY" || { fail "proxy $PROXY does not answer $who: /var/log/agent-proxy"; probes=0; }
done
if [ "$probes" = 1 ]; then
  pass "proxy port works for $AGENT and ${others[*]}"
  for target in "${lan[@]}"; do refused "LAN $target" tcp "$target"; done
  for target in "${internet[@]}"; do refused "internet $target" tcp "$target"; done
  for target in "${dns[@]}"; do
    refused "DNS $target, UDP" query "$target" +notcp
    refused "DNS $target, TCP" query "$target" +tcp
  done
  refused "Nix daemon" daemon
  read -ra closed <<<"$CLOSED"
  for target in "${closed[@]}"; do refused "loopback $target" tcp "$target"; done
  [[ "${lan[*]} ${internet[*]}" == *"["* ]] || warn "IPv6 not probed: no such target given"
else
  fail "LAN, DNS, internet and loopback not probed"
fi

if [ "$probes" = 1 ]; then
  echo "Ways out"
  read -ra allowed <<<"$ALLOWED_HOSTS"
  for host in "${allowed[@]}"; do
    if http "$AGENT" --proxy "http://$PROXY" "https://$host/"; then pass "$host through the proxy"; else fail "$host does not answer $AGENT through the proxy"; fi
    refused "$host without the proxy" direct "https://$host/"
  done
  if direct "$me" "https://$UNLISTED/"; then by_proxy "unlisted $UNLISTED" http_connect 403 "https://$UNLISTED/"; else fail "unlisted $UNLISTED: no answer for $me either, so it proves nothing"; fi
  for target in "${lan[@]}"; do by_proxy "LAN $target through the proxy" http_connect 403 "https://$target/"; done
  by_proxy "plain HTTP" http_code 405 "http://${allowed[0]%:*}/"
  if [ "$(http "$AGENT" --noproxy '*' -w '%{http_code}' "http://$MODEL_FORWARD/v1/models" || true)" = 200 ]; then
    pass "model server answers through the forward"
  else
    fail "model server does not answer on $MODEL_FORWARD: $MODEL_SERVER_FILE, /var/log/agent-proxy"
  fi
  if [ "$(http "$AGENT" --noproxy '*' -w '%{http_code}' "http://$MODEL_FORWARD/api/pull" || true)" = 403 ]; then
    pass "model server's other paths: refused by the forward"
  else
    fail "the forward does not refuse /api/pull"
  fi
fi
warn "not covered by pf: ICMP, names looked up by the system, what other accounts' services do for $AGENT (docs/user/ammi.md)"

if [ -n "$RESEARCH" ]; then
  echo "Research"
  tool() { # tool <name> <argument> <value>: the service's answer to the agent; over the limit it waits, three times at most
    local answer=""
    for _ in 1 2 3 4; do
      answer=$(as "$AGENT" "$CURL" -q -s --max-time 40 --noproxy '*' -H 'Content-Type: application/json' \
        -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"$1\",\"arguments\":{\"$2\":\"$3\"}}}" "$RESEARCH" 2>/dev/null || true)
      [[ $answer == *"wait a minute"* ]] || break
      sleep "$LIMIT_SECONDS"
    done
    printf %s "$answer"
  }
  got=$(tool read url "https://$UNLISTED/")
  if [[ $got == *'"isError":false'* ]]; then pass "$AGENT can read a public page"; else fail "$AGENT cannot read https://$UNLISTED/: '${got:0:200}': $REFUSED_NAMES_FILE, /var/log/agent-proxy/research.log"; fi
  got=$(tool read url "https://$INSIDE_NAME/")
  if [[ $got != *"does not lead to a public address"* ]]; then
    fail "$INSIDE_NAME, a public name of 127.0.0.1, is not refused: '${got:0:200}'"
  elif [[ $("$DIG" +short +time=3 +tries=1 "$INSIDE_NAME" A 2>/dev/null || true) == 127.* ]]; then
    pass "a name that leads to an inside address: refused by the service"
  else
    warn "$INSIDE_NAME does not resolve here, so its refusal proves nothing"
  fi
  refused_names=$(sed 's/#.*//' "$REFUSED_NAMES_FILE" 2>/dev/null | grep -E '[a-zA-Z]' | grep -v : | tr -d ' \t' || true)
  [ -n "$refused_names" ] || fail "no name in $REFUSED_NAMES_FILE, or not readable for $me: none tried"
  for refused_name in $refused_names; do
    # By the list, and not because it leads nowhere.
    got=$(tool read url "https://$refused_name/")
    if [[ $got == *"this name is refused"* ]]; then pass "$refused_name: refused by the service"; else fail "$refused_name is not refused: '${got:0:200}'"; fi
    # The question that the service asks, and only the answers: IPv4, IPv6.
    got=$(for kind in A AAAA; do "$CURL" -q -s --max-time 15 -H 'Accept: application/dns-json' "https://1.1.1.1/dns-query?name=$refused_name&type=$kind" 2>/dev/null || true; done)
    if grep -qE '"data": ?"([0-9]+(\.[0-9]+){3}|[0-9a-f]*:[0-9a-f:.]*)"' <<<"$got"; then
      :
    # 0: no such record, 3: no such name; anything else is an error of the resolver.
    elif [ "$(grep -oE '"Status": ?[03][,}]' <<<"$got" | wc -l)" -lt 2 ]; then
      warn "$refused_name: no answer from 1.1.1.1 on whether it has a public address"
    else
      warn "$refused_name has no public address: if it leads home, list that address too"
    fi
  done
  got=$(tool search query test)
  case $got in
  *'"isError":false'*) pass "$AGENT can search" ;;
  *"not set up"*) warn "search is not set up: no usable address in $SEARCH_SERVER_FILE" ;;
  *) fail "search does not work: '${got:0:200}'" ;;
  esac
fi

if [ -n "$OPENCODE" ]; then
  echo "OpenCode server"
  secret() { # secret <what> <file> <group>
    if [ "$(stat -c '%U %G %a' "$2" 2>/dev/null)" = "root $3 640" ]; then pass "$1 is closed to others"; else fail "$2 is not mode 640 of root and $3"; fi
  }
  secret "the server's password file" "$PASSWORD_FILE" "$AGENT"
  secret "the way in's password file" "$WAY_IN_PASSWORD_FILE" "$PROXY_ACCOUNT"
  # The server shows its page without a password, the way in shows nothing.
  locked=0
  for want in "$OPENCODE 200" "$WAY_IN 401"; do
    at=${want% *}
    page=$(http "$me" --noproxy '*' -w '%{http_code}' "http://$at/" || true)
    api=$(http "$me" --noproxy '*' -w '%{http_code}' "http://$at/api/session" || true)
    if [ "$page" != "${want#* }" ]; then
      fail "OpenCode on $at: the page answers '$page' instead of ${want#* }: /var/log/agent-opencode, /var/log/agent-proxy"
    elif [ "$api" = 401 ]; then
      pass "OpenCode on $at: no password, no API"
      [ "$at" != "$WAY_IN" ] || locked=1
    else
      fail "OpenCode on $at: the API answers '$api' without a password"
    fi
  done
  allowlist "way in" "$WAY_IN_LOADED_FILE"
  if [ "$locked" = 1 ] && loaded "$WAY_IN_LOADED_FILE"; then
    # Without a password the way in says 401 even when nothing is behind it. The password goes through a pipe, never in arguments.
    behind=$("$SUDO" cat "$WAY_IN_PASSWORD_FILE" 2>/dev/null | sed 's/["\\]/\\&/g; s/.*/user = "opencode:&"/' |
      http "$me" --noproxy '*' -K - -w '%{http_code}' "http://$WAY_IN/api/session" || true)
    case $behind in
    200) pass "OpenCode answers through the way in" ;;
    502) warn "nothing answers behind the way in: /var/log/agent-opencode" ;;
    *) warn "the way in answers '$behind' to its own password: /var/log/agent-proxy/opencode-in.log" ;;
    esac
  else
    warn "way in's password not tried: only where the page and the API ask for it and the allowlist is loaded"
  fi
fi

echo "Everyone else"
# Newer versions of sshd print AllowUsers, older ones allowusers.
for who in "${others[@]}"; do
  if grep -qix "allowusers $who" <<<"$("$SUDO" "$SSHD" -T -C "user=$who,host=x,addr=192.0.2.1" 2>/dev/null || true)"; then pass "sshd admits $who"; else fail "sshd does not admit $who"; fi
done
if [ -n "$MODEL_URL" ]; then
  if curl -fsS --max-time 5 "$MODEL_URL/api/version" >/dev/null 2>&1; then pass "model server answers on loopback"; else fail "model server does not answer on $MODEL_URL"; fi
fi
[ -z "$MODEL_LOADED_FILE" ] || allowlist "model server" "$MODEL_LOADED_FILE"
echo "Only another machine can show: a new ssh login here${MODEL_URL:+, and curl http://<this Mac>:${MODEL_URL##*:}/api/version from a listed client}"

exit "$failed"
