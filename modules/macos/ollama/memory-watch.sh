# `ollama-memory-watch`: one pass that reloads $MODEL when its runner is above $LIMIT_MB and idle (docs/user/ammi.md).

# Holds the pid of the runner this script unloaded until the model is back; "none" when the runner had died.
pending="$STATE_DIR/reload-pending"
# Holds the pid of a runner that was above the limit right after its load; reloading it again would not help.
too_big="$STATE_DIR/above-limit-when-fresh"
last_error="$STATE_DIR/last-error"
mkdir -p "$STATE_DIR"

log() { echo "$(date '+%F %T') $*"; }
# Runs every few minutes: the same error is written once, until a pass succeeds. A terminal always sees it.
fail() {
  if [ -t 2 ] || [ "$(cat "$last_error" 2>/dev/null)" != "$*" ]; then log "$*" >&2; fi
  echo "$*" >"$last_error"
  exit 1
}
done_ok() {
  rm -f "$last_error"
  exit 0
}

# yes, no, or unknown when the API gives no usable answer.
listed() {
  local answer
  answer=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/ps" 2>/dev/null |
    jq -r --arg m "$MODEL" 'if any(.models[]; .name == $m or .name == $m + ":latest") then "yes" else "no" end' 2>/dev/null) || answer=""
  echo "${answer:-unknown}"
}

generate() { # generate <max seconds> [<jq filter that adds fields>]
  curl -fsS --max-time "$1" "$OLLAMA_URL/api/generate" -d "$(jq -nc --arg m "$MODEL" "{model: \$m} ${2:-}")" >/dev/null 2>&1
}

# Sets pid and port; pid is empty without a runner.
read_runner() {
  local found
  found=$(find_runner "$MODEL") || fail "cannot list the processes"
  [[ $found != *$'\n'* ]] || fail "more than one runner of $MODEL"
  read -r pid port <<<"$found"
}

# Without keep_alive, so the server's OLLAMA_KEEP_ALIVE applies.
load() {
  generate "$LOAD_TIMEOUT_SECONDS" || fail "loading $MODEL failed; trying again on the next pass"
  read_runner
  [ -n "$pid" ] || fail "$MODEL did not come back after the load request; trying again on the next pass"
  rm -f "$pending"
  after=$(footprint_mb "$pid") || fail "cannot read the footprint of the reloaded $MODEL"
  if [ "$after" -gt "$LIMIT_MB" ]; then echo "$pid" >"$too_big"; fi
}

# CPU time of the runner in 1/100 s; macOS prints minutes:seconds.hundredths.
cpu_time() {
  local time
  time=$("$PS" -o time= -p "$1") || return 1
  [[ $time =~ ^[[:space:]]*([0-9]+):([0-9]{2})[.,]([0-9]{2})[[:space:]]*$ ]] || return 1
  echo $(((10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]}) * 100 + 10#${BASH_REMATCH[3]}))
}

# A running request holds two connections: client to server and server to runner. Without one of them nothing runs.
request_open() {
  local state
  # As a normal user, macOS' netstat prints nothing and exits 0.
  state=$("$LSOF" -nP -iTCP:"$SERVER_PORT" -iTCP:"$port" -FnT 2>/dev/null | awk -v server=":$SERVER_PORT" -v runner=":$port" '
    function on(suffix) { return substr(here, length(here) - length(suffix) + 1) == suffix }
    /^n/ { here = substr($0, 2); sub(/->.*/, "", here) }
    $0 == "TST=LISTEN" && on(server) { server_listens = 1 }
    $0 == "TST=LISTEN" && on(runner) { runner_listens = 1 }
    $0 == "TST=ESTABLISHED" && on(server) { client = 1 }
    $0 == "TST=ESTABLISHED" && on(runner) { work = 1 }
    END {
      if (!server_listens || !runner_listens) print "unreadable"
      else if (client && work) print "open"
      else print "none"
    }') || state=unreadable
  [ "$state" != unreadable ] || fail "cannot read the connections of the server and the runner"
  [ "$state" = open ]
}

idle() {
  local before after
  before=$(cpu_time "$pid") || fail "cannot read the CPU time of the runner"
  if request_open; then return 1; fi
  "$SLEEP" "$IDLE_SAMPLE_SECONDS"
  if request_open; then return 1; fi
  after=$(cpu_time "$pid") || fail "cannot read the CPU time of the runner"
  # An idle runner still refreshes its GPU residency every second, so its CPU time moves a little.
  [ $((after - before)) -le "$IDLE_CPU_HUNDREDTHS" ]
}

pid="" port="" after=""
read_runner

if [ -z "$pid" ]; then
  is_listed=$(listed)
  [ "$is_listed" != unknown ] || fail "no runner of $MODEL, and the API does not answer"
  # The server lists a dead runner until someone unloads it: a model no longer listed was stopped or evicted since.
  if [ "$is_listed" = no ] && [ "$(cat "$pending" 2>/dev/null)" = none ]; then rm -f "$pending"; fi
  if [ -e "$pending" ]; then
    load
    log "$MODEL loaded again: footprint $after MiB (limit $LIMIT_MB MiB)"
    done_ok
  fi
  if [ "$is_listed" = yes ]; then
    echo none >"$pending"
    fail "no runner of $MODEL although the server lists it as loaded; loading it on the next pass"
  fi
  # Stopped by hand or evicted for another model: loading it here would evict that one again.
  fail "no runner: $MODEL is not loaded (stopped, evicted or not used yet); the next request loads it"
fi

[[ $port =~ ^[0-9]+$ ]] || fail "cannot read the port of the runner"
# Another pid: a request has loaded the model since. The same pid: the unload still waits for a request.
if [ "$(cat "$pending" 2>/dev/null)" != "$pid" ]; then rm -f "$pending"; fi

before=$(footprint_mb "$pid") || fail "cannot read the footprint of the runner"
[ "$before" -gt "$LIMIT_MB" ] || done_ok
if [ "$(cat "$too_big" 2>/dev/null)" = "$pid" ]; then
  fail "$MODEL is above $LIMIT_MB MiB right after a load; raise my.ollama.memoryWatch.maxFootprintMb"
fi
idle || done_ok

old=$pid
echo "$old" >"$pending"
generate 30 '+ {keep_alive: 0}' || fail "the unload request for $MODEL failed"
waited=0
until [ "$(listed)" = no ]; do
  # Another runner: a waiting request has brought the model back already.
  read_runner
  if [ -n "$pid" ] && [ "$pid" != "$old" ]; then break; fi
  [ "$waited" -lt "$UNLOAD_TIMEOUT_SECONDS" ] || fail "$MODEL is still loaded ${UNLOAD_TIMEOUT_SECONDS}s after the unload request"
  "$SLEEP" 2
  waited=$((waited + 2))
done
load
log "$MODEL reloaded: footprint $before MiB -> $after MiB (limit $LIMIT_MB MiB)"
done_ok
