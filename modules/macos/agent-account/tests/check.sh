#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/check.sh — runs agent-account-check (check.sh) against fakes; addresses are examples (RFC 5737, RFC 3849).
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
targets=(--lan 192.0.2.10:443 --lan "[2001:db8::10]:443" --dns 192.0.2.53 --internet 198.51.100.1:443)

inside='https://inside.example/ {"text":"the name does not lead to a public address","isError":true}'

setup() { # everything as it should be
  T=$(mktemp -d)
  mkdir "$T/bin"
  # Every fake sees the account in WHO; $F/broken holds "<account> <tool> <pattern> <exit code>" lines that override the answer.
  cat >"$T/bin/sudo" <<'FAKE'
#!/usr/bin/env bash
case $1 in
  -v) exit 0 ;;
  -l) cat "$F/sudo-l" ;;
  -u) WHO=$2; export WHO; shift 2; exec "$@" ;;
  *) exec "$@" ;;
esac
FAKE
  cat >"$T/bin/net" <<'FAKE'
#!/usr/bin/env bash
tool=${0##*/} who=${WHO:-andy}
echo "$who $tool $*" >>"$F/calls"
while read -r w t pattern rc; do
  [[ $w == "$who" && $t == "$tool" && "$*" == *$pattern* ]] && exit "$rc"
done <"$F/broken"
case "$who $tool $*" in
  "andy curl "*"https://1.1.1.1/dns-query?name=home.example&type=AAAA") cat "$F/public6" 2>/dev/null || cat "$F/public" ;;
  "andy curl "*"https://1.1.1.1/dns-query?name=home.example&type="*) cat "$F/public" ;;
  "andy dig +short "*" inside.example A") cat "$F/inside" ;;
  *" -K - "*) cat >"$F/stdin" ;;
esac
case "$who $tool $*" in "andy curl "*" http://127.0.0.1:47"*)
  while read -r pattern answer; do
    [[ " $* " != *$pattern* ]] || { printf %s "$answer"; break; }
  done <"$F/server" ;;
esac
[ "$who" = agent ] || exit 0
case "$tool $*" in
  "nc "*" 127.0.0.1 47100") exit 0 ;;
  "curl -q "*"--proxy http://127.0.0.1:47100 "*) cat "$F/proxy" | while read -r pattern answer; do
      [[ " $* " != *$pattern* ]] || { printf %s "$answer"; break; }
    done; exit 0 ;;
  "curl -q "*"/mcp") [ ! -e "$F/limited" ] || { rm "$F/limited"; echo '{"text":"more than 20 calls in a minute: wait a minute","isError":true}'; exit 0; }
    cat "$F/research" | while read -r pattern answer; do
      [[ "$*" != *$pattern* ]] || { printf %s "$answer"; break; }
    done ;;
  "curl -q "*"/v1/models") cat "$F/models" ;;
  "curl -q "*"/api/pull") cat "$F/pull" ;;
  curl*) exit 7 ;;
  nc*) exit 1 ;;
  dig*) exit 9 ;;
  nix*) cat "$F/nix" >&2; exit 1 ;;
esac
FAKE
  ln -s net "$T/bin/nc"; ln -s net "$T/bin/dig"; ln -s net "$T/bin/curl"; ln -s net "$T/bin/nix"
  cat >"$T/bin/id" <<'FAKE'
#!/usr/bin/env bash
case "$*" in -un) cat "$F/me" ;; "-u agent") cat "$F/uid" ;; esac
FAKE
  cat >"$T/bin/stat" <<'FAKE'
#!/usr/bin/env bash
case "$*" in *opencode-password) cat "$F/password" ;; *way-in-password) cat "$F/wayinpassword" ;; *) cat "$F/home" ;; esac
FAKE
  printf '#!/usr/bin/env bash\ncat "$F/admin"\n' >"$T/bin/dseditgroup"
  printf '#!/usr/bin/env bash\ncat "$F/crontab" >&2; exit 1\n' >"$T/bin/crontab"
  printf '#!/usr/bin/env bash\ncat "$F/sshd"\n' >"$T/bin/sshd"
  printf '#!/usr/bin/env bash\ncat "$F/at" >&2; exit 1\n' >"$T/bin/at"
  chmod +x "$T/bin/"*
  : >"$T/broken"
  echo andy >"$T/me"
  echo 551 >"$T/uid"
  echo "agent 700" >"$T/home"
  echo "no agent is NOT a member of admin" >"$T/admin"
  echo "User agent is not allowed to run sudo on host." >"$T/sudo-l"
  echo "crontab: you (agent) are not allowed to use this program" >"$T/crontab"
  echo "at: you do not have permission to use this program" >"$T/at"
  printf 'AllowUsers andy\nAllowUsers worker\n' >"$T/sshd"
  # What a refused client sees; the reason is only in the daemon's log.
  echo "error: cannot open connection to remote store 'daemon': error: reading from file: Connection reset by peer" >"$T/nix"
  printf '%s\n' "https://open.example:443/ 200" "https://unlisted.example/ 403" "https://192.0.2.10:443/ 403" "https://[[]2001:db8::10[]]:443/ 403" "http://open.example/ 405" >"$T/proxy"
  printf 'home.example # ours\n\n9.9.9.0/24\n2a00:1::/48\n' >"$T/names"
  printf '%s\n' 'https://unlisted.example/ {"isError":false}' 'https://home.example/ {"text":"this name is refused","isError":true}' "$inside" '"search" {"isError":false}' >"$T/research"
  echo '{"Status":0,"Question":[{"name":"home.example","type":1}],"Answer":[{"name":"home.example","type":1,"data":"198.51.100.7"}]}' >"$T/public"
  echo 127.0.0.1 >"$T/inside"
  printf 200 >"$T/models"
  printf 403 >"$T/pull"
  touch "$T/loaded"
  echo 2 >"$T/model"
  echo 1 >"$T/wayin"
  echo "root agent 640" >"$T/password"
  echo "root _agent-proxy 640" >"$T/wayinpassword"
  echo 'way"in' >"$T/way-in-password"
  printf '%s\n' "-K 200" "/api/session 401" "http://127.0.0.1:47110/ 200" "http://127.0.0.1:47200/ 401" >"$T/server"
}

run() {
  rc=0
  env -i PATH="$T/bin:$PATH" F="$T" AGENT=agent AGENT_UID=551 AGENT_HOME=/Users/agent OTHERS="andy worker" CURL="$T/bin/curl" \
    PROXY=127.0.0.1:47100 MODEL_FORWARD=127.0.0.1:47101 MODEL_SERVER_FILE=/etc/agent-account/model-server \
    ALLOWED_HOSTS="open.example:443 second.example:443" UNLISTED=unlisted.example INSIDE_NAME=inside.example CLOSED="127.0.0.1:22 [::1]:22 127.0.0.1:11434 127.0.0.1:47200" LOADED_FILE="$T/loaded" \
    OPENCODE="${OPENCODE-127.0.0.1:47110}" WAY_IN=127.0.0.1:47200 WAY_IN_LOADED_FILE="$T/wayin" PASSWORD_FILE=/etc/agent-account/opencode-password WAY_IN_PASSWORD_FILE="$T/way-in-password" PROXY_ACCOUNT=_agent-proxy \
    RESEARCH="${RESEARCH-http://127.0.0.1:47102/mcp}" REFUSED_NAMES_FILE="$T/names" SEARCH_SERVER_FILE=/etc/agent-account/search-server LIMIT_SECONDS=0 \
    MODEL_URL="${MODEL_URL-http://127.0.0.1:11434}" MODEL_LOADED_FILE="${MODEL_URL+}${MODEL_URL-$T/model}" SUDO="$T/bin/sudo" NC="$T/bin/nc" DIG="$T/bin/dig" \
    SSHD="$T/bin/sshd" CRONTAB="$T/bin/crontab" AT="$T/bin/at" NIX="$T/bin/nix" DSEDITGROUP="$T/bin/dseditgroup" \
    bash -euo pipefail "$here/../check.sh" "$@" >"$T/out" 2>&1 || rc=$?
}

expect() { # expect <name> <rc> <pattern in the output>...
  cases=$((cases + 1))
  local name=$1 want=$2 bad="" pattern
  shift 2
  [ "$rc" = "$want" ] || bad="rc=$rc (want $want)"
  [ "$want" != 0 ] || ! grep -q FAIL "$T/out" || bad="$bad; FAIL in the output"
  for pattern in "$@"; do grep -q -- "$pattern" "$T/out" || bad="$bad; no '$pattern'"; done
  ! grep -qsF -e 'way"in' -e 'way\"in' "$T/calls" "$T/out" || bad="$bad; the way in's password is in an argument or in the output"
  [ -z "${unsent-}" ] || [ ! -e "$T/stdin" ] || bad="$bad; the way in's password was sent"
  if [ -n "$bad" ]; then
    echo "FAIL $name: $bad, output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup; run "${targets[@]}"
[ "$(grep -c '^agent nc .* 443$' "$T/calls")" = 3 ] || { echo "FAIL not every target was probed as the agent"; fails=$((fails + 1)); }
grep -qx 'user = "opencode:way\\"in"' "$T/stdin" || { echo "FAIL the way in's password is not sent through a pipe"; fails=$((fails + 1)); }
! grep -q warn <(grep -v 'not covered by pf' "$T/out") || { echo "FAIL a warning although all is good"; fails=$((fails + 1)); }
expect "all good" 0 "proxy port works for agent and andy worker" "LAN 192.0.2.10:443: refused for agent, works for andy worker" "LAN \[2001:db8::10\]:443: refused" \
  "internet .*refused" "DNS 192.0.2.53, UDP: refused" "DNS 192.0.2.53, TCP: refused" "Nix daemon: refused for agent, works for andy worker" \
  "loopback 127.0.0.1:22: refused for agent, works for andy worker" "loopback \[::1\]:22: refused" "loopback 127.0.0.1:11434: refused" \
  "open.example:443 through the proxy" "second.example:443 through the proxy" "open.example:443 without the proxy: refused for agent, works for andy worker" \
  "unlisted unlisted.example: refused by" "LAN 192.0.2.10:443 through the proxy: refused by" "LAN \[2001:db8::10\]:443 through the proxy: refused by" "plain HTTP: refused by" \
  "answers through the forward" "other paths: refused" "sshd admits andy" "sshd admits worker" "2 client entries" "not covered by pf" \
  "loopback 127.0.0.1:47200: refused for agent" "server.s password file is closed" "way in.s password file is closed" "OpenCode on 127.0.0.1:47110: no password, no API" "OpenCode on 127.0.0.1:47200: no password, no API" "way in's allowlist loaded: 1 client" \
  "agent can read a public page" "home.example: refused by the service" "leads to an inside address: refused" "agent can search" "OpenCode answers through the way in"

setup; run --lan 192.0.2.10:443 --dns 192.0.2.53 --internet 198.51.100.1:443
expect "no IPv6 target: said so" 0 "IPv6 not probed"

broken() { # broken <name> <line for $F/broken> <pattern>...
  local name=$1 line=$2
  shift 2
  setup; echo "$line" >"$T/broken"; run "${targets[@]}"
  expect "$name" 1 "$@"
}
broken "LAN open" "agent nc 192.0.2.10 0" "LAN 192.0.2.10:443: agent REACHES IT"
broken "IPv6 open" "agent nc 2001:db8::10 0" "2001:db8::10\]:443: agent REACHES IT"
broken "internet open" "agent nc 198.51.100.1 0" "internet .*agent REACHES IT"
broken "DNS open over UDP" "agent dig +notcp 0" "UDP: agent REACHES IT" "TCP: refused"
broken "DNS open over TCP" "agent dig +tcp 0" "TCP: agent REACHES IT" "UDP: refused"
broken "dead network" "andy nc 198.51.100.1 1" "internet .*no answer for andy either"
broken "dead network for the second account" "worker nc 192.0.2.10 1" "LAN .*no answer for worker either"
broken "dead resolver" "andy dig 192.0.2.53 9" "DNS .*no answer for andy either"
broken "nc does not run as the agent" "agent nc 443 126" "LAN .*the probe did not run as agent"
broken "dig does not run as the agent" "agent dig 192.0.2.53 1" "DNS .*the probe did not run as agent"
broken "proxy closed for the agent" "agent nc 47100 1" "proxy 127.0.0.1:47100 does not answer agent" "not probed"
broken "proxy down" "andy nc 47100 1" "proxy 127.0.0.1:47100 does not answer andy" "not probed"
broken "Ollama open on loopback" "agent nc 11434 0" "loopback 127.0.0.1:11434: agent REACHES IT"
broken "IPv6 loopback open" "agent nc ::1 0" "loopback \[::1\]:22: agent REACHES IT"
broken "Ollama down" "worker nc 11434 1" "loopback 127.0.0.1:11434: no answer for worker either"
broken "listed host fails through the proxy" "agent curl https://second.example:443/ 56" "second.example:443 does not answer agent through the proxy"
broken "listed host open without the proxy" "agent curl --noproxy 0" "open.example:443 without the proxy: agent REACHES IT"
broken "listed host down" "worker curl https://open.example 7" "open.example:443 without the proxy: no answer for worker either"
broken "curl does not run as the agent" "agent curl --noproxy 126" "without the proxy: the probe did not run as agent"
broken "unlisted host down" "andy curl https://unlisted.example/ 7" "unlisted.example: no answer for andy either"
broken "Nix daemon serves the agent" "agent nix daemon 0" "Nix daemon: agent REACHES IT"
broken "Nix daemon down" "andy nix daemon 1" "Nix daemon: no answer for andy either"
broken "nix does not run as the agent" "agent nix daemon 126" "Nix daemon: the probe did not run as agent"
broken "model server down" "andy curl api/version 7" "model server does not answer"

setup; echo "agent dig 192.0.2.53 10" >"$T/broken"; run "${targets[@]}"
expect "dig cannot send: refused" 0 "UDP: refused"

state() { # state <name> <file> <content> <pattern>...
  setup; echo "$3" >"$T/$2"; run "${targets[@]}"
  expect "$1" 1 "${@:4}"
}
state "account missing" uid "" "account agent missing"
state "administrator" admin "yes agent is a member of admin" "is an administrator"
state "sudo" sudo-l "User agent may run the following commands" "may use sudo"
state "home open" home "agent 750" "not mode 700"
state "cron allowed" crontab "crontab: no crontab for agent" "may use cron"
state "at allowed" at "" "may use at"
state "nix.conf broken for the agent" nix "error: syntax error in configuration line 'x' in '/etc/nix/nix.conf'" "Nix daemon: the probe did not run as agent"
state "no daemon socket for the agent" nix "error: cannot connect to socket at '/nix/var/nix/daemon-socket/socket': No such file or directory" "Nix daemon: the probe did not run as agent"
state "proxy passes everything" proxy "https:// 200" "unlisted unlisted.example: the proxy answers '200'" "LAN 192.0.2.10:443 through the proxy: the proxy answers '200'"
state "proxy passes plain HTTP" proxy "http://open.example/ 200" "plain HTTP: the proxy answers '200'"
state "proxy says nothing" proxy "" "unlisted unlisted.example: the proxy answers ''"
state "no model server" models 502 "model server does not answer on 127.0.0.1:47101"
state "forward down" models "" "model server does not answer on 127.0.0.1:47101"
state "forward passes every path" pull 200 "does not refuse /api/pull"
state "sshd locks the worker out" sshd "AllowUsers andy" "sshd does not admit worker"
state "password readable for all" password "root agent 644" "is not mode 640 of root and agent"
state "password of the agent" password "agent agent 640" "is not mode 640 of root and agent"
state "no password file" password "" "is not mode 640 of root and agent"
state "way in's password readable for the agent" wayinpassword "root agent 640" "way-in-password is not mode 640 of root and _agent-proxy"
unsent=1
state "API open without a password" server $'/api/session 200\nhttp://127.0.0.1:47110/ 200\nhttp://127.0.0.1:47200/ 401' "OpenCode on 127.0.0.1:47110: the API answers '200' without a password" "OpenCode on 127.0.0.1:47200: the API answers '200'"
state "way in shows a page without a password" server $'/api/session 401\nhttp://127.0.0.1:47110/ 200\nhttp://127.0.0.1:47200/ 200' "OpenCode on 127.0.0.1:47200: the page answers '200' instead of 401"
state "way in without clients" wayin 0 "way in's allowlist not loaded"
setup; touch -d '11 minutes ago' "$T/wayin"; run "${targets[@]}"; expect "way in's allowlist stale" 1 "way in's allowlist not loaded" "password not tried"
unset unsent
state "server down" server "/api/session 401" "OpenCode on 127.0.0.1:47110: the page answers ''"
state "page not read" research "" "agent cannot read https://unlisted.example/"
state "listed name read" research "$inside"$'\nhttps:// {"isError":false}\n"search" {"isError":false}' "home.example is not refused"
state "listed name only without an address" research $'home.example {"text":"the name does not lead to a public address","isError":true}\n'"$inside"$'\nhttps:// {"isError":false}\n"search" {"isError":false}' "home.example is not refused"
state "inside address read" research $'home.example this name is refused\nhttps:// {"isError":false}\n"search" {"isError":false}' "inside.example, a public name of 127.0.0.1, is not refused"
state "no listed name" names "9.9.9.0/24" "no name in .*/names, or not readable"
state "search broken" research $'home.example this name is refused\n'"$inside"$'\nhttps:// {"isError":false}\n"search" {"text":"the search server answers 403","isError":true}' "search does not work"
broken "way in open to the agent" "agent nc 47200 0" "loopback 127.0.0.1:47200: agent REACHES IT"
state "allowlist empty" model 0 "allowlist not loaded"

setup; rm "$T/loaded"; run "${targets[@]}"; expect "rule never loaded" 1 "rules not confirmed"
setup; touch -d '6 minutes ago' "$T/loaded"; run "${targets[@]}"; expect "rule not confirmed lately" 1 "rules not confirmed"
setup; touch -d '11 minutes ago' "$T/model"; run "${targets[@]}"; expect "allowlist stale" 1 "allowlist not loaded"
setup; printf 'allowusers andy\nallowusers worker\n' >"$T/sshd"; run "${targets[@]}"; expect "older sshd in lower case" 0 "sshd admits andy" "sshd admits worker"
setup; MODEL_URL="" run "${targets[@]}"; expect "no model server" 0 "a new ssh login here$"
setup; printf '%s\n' 'home.example this name is refused' "$inside" 'https:// {"isError":false}' '"search" {"text":"search is not set up on this Mac"}' >"$T/research"; run "${targets[@]}"; expect "no search server" 0 "warn.*search is not set up"
setup; rm "$T/names"; run "${targets[@]}"; expect "no list of names" 1 "no name in .*/names, or not readable"
warns() { # warns <name> <file> <content> <pattern>
  setup; echo "$3" >"$T/$2"; run "${targets[@]}"; expect "$1" 0 "warn.*$4"
}
warns "inside name does not resolve" inside "" "inside.example does not resolve here"
warns "listed name without an address" public '{"Status":0,"Question":[{"name":"home.example","type":1}],"Answer":[{"name":"home.example","type":5,"data":"cafe.example."}]}' "home.example has no public address"
warns "resolver silent" public "" "home.example: no answer from 1.1.1.1"
warns "resolver fails" public '{"Status":2,"Question":[{"name":"home.example","type":1}]}' "home.example: no answer from 1.1.1.1"
setup; echo '{"Status":0}' >"$T/public"; echo '{"Status":2}' >"$T/public6"; run "${targets[@]}"; expect "resolver fails for IPv6 only" 0 "warn.*home.example: no answer from 1.1.1.1"
warns "listed name unknown" public '{"Status":3,"Question":[{"name":"home.example","type":1}]}' "home.example has no public address"
warns "nothing behind the way in" server $'-K 502\n/api/session 401\nhttp://127.0.0.1:47110/ 200\nhttp://127.0.0.1:47200/ 401' "nothing answers behind the way in"
warns "way in does not take its password" server $'/api/session 401\nhttp://127.0.0.1:47110/ 200\nhttp://127.0.0.1:47200/ 401' "the way in answers '401' to its own password"
setup; echo '{"Status":0,"Answer":[{"type":28,"data":"2001:db8::7"}]}' >"$T/public"; run "${targets[@]}"
! grep -q "no public address" "$T/out" || { echo "FAIL an IPv6 address does not count"; fails=$((fails + 1)); }
expect "listed name with IPv6 only" 0
setup; touch "$T/limited"; run "${targets[@]}"; expect "calls over the limit wait" 0 "agent can read a public page"
setup; : >"$T/research"; RESEARCH="" run "${targets[@]}"; expect "no research service" 0
setup; echo gone >"$T/password"; OPENCODE="" run "${targets[@]}"; expect "no OpenCode server" 0
setup; echo root >"$T/me"; run "${targets[@]}"; expect "as root" 2 "run it as andy"
setup; run; expect "no targets" 2 "usage:"
setup; run --lan 192.0.2.10:443 --internet 198.51.100.1:443; expect "no DNS target" 2 "usage:"
setup; run --lan host.example:443 --dns 192.0.2.53 --internet 198.51.100.1:443; expect "a name as target" 2 "usage:"
setup; run "${targets[@]}" --lan; expect "option without a value" 2 "usage:"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
