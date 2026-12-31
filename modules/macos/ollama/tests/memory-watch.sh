#!/usr/bin/env bash
# Usage: modules/macos/ollama/tests/memory-watch.sh — runs ollama-memory-watch (runner.sh + memory-watch.sh) against fake ps/footprint/lsof/curl/sleep.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0

# Runner 200 of m:mlx on port 50200, 17000 MiB once reloaded as 201; 300 is the embedding model.
setup() {
  T=$(mktemp -d)
  mkdir "$T/bin"
  cat "$here/../runner.sh" "$here/../memory-watch.sh" >"$T/script"
  cat >"$T/bin/ps" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *time=* ]]; then
  t=$(cat "$F/cpu"); echo $((t + $(cat "$F/cpu_step"))) >"$F/cpu"
  printf '%3d:%02d.%02d\n' $((t / 6000)) $((t / 100 % 60)) $((t % 100))
  exit
fi
echo "    1     0 /sbin/launchd"
echo "  100     1 /opt/homebrew/bin/ollama serve"
echo "  300   100 /opt/homebrew/Cellar/ollama/1/libexec/ollama runner --model embeddinggemma:latest --port 50300 --ctx-size 2048"
echo "  400     1 /opt/homebrew/bin/ollama runner --model m:mlx --port 50400"
echo "  401   100 grep ollama runner --model m:mlx"
[ -e "$F/runner" ] && echo "  $(cat "$F/runner")   100 /opt/homebrew/Cellar/ollama/1/libexec/ollama runner --model m:mlx --port 50200 --ctx-size 65536 --parent-pipe"
exit 0
EOF
  cat >"$T/bin/footprint" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "-f bytes -p $(cat "$F/runner")" ] || exit 1
[ -e "$F/footprint_text" ] && { cat "$F/footprint_text"; exit; }
b=$(($(cat "$F/mb") * 1048576))
printf 'ollama [1]: 64-bit    Footprint: 1 B (16384 bytes per page)\n  1 B  0 B  0 B  7  TOTAL\n\nAuxiliary data:\n    phys_footprint: %s B\n    phys_footprint_peak: 99999999999 B\n' "$b"
EOF
  cat >"$T/bin/lsof" <<'EOF'
#!/usr/bin/env bash
[ "$*" = "-nP -iTCP:11434 -iTCP:50200 -FnT" ] || { echo "lsof: unexpected arguments: $*" >&2; exit 1; }
[ -e "$F/lsof_empty" ] && exit 1
socket() { printf 'f%s\nn%s\nTST=%s\nTQR=0\nTQS=0\n' "$@"; }
# conn_late: a request that arrives during the CPU sample.
[ -e "$F/conn_late" ] && [ -e "$F/sleeps" ] && touch "$F/client" "$F/work"
echo p100
[ -e "$F/server_unseen" ] || socket 4 "*:11434" LISTEN
[ -e "$F/client" ] && socket 9 "192.0.2.1:11434->192.0.2.9:60001" ESTABLISHED
[ -e "$F/client_closing" ] && socket 9 "192.0.2.1:11434->192.0.2.9:60001" CLOSE_WAIT
[ -e "$F/client6" ] && socket 9 "[::1]:11434->[::1]:60001" ESTABLISHED
[ -e "$F/work" ] && socket 10 "127.0.0.1:60002->127.0.0.1:50200" ESTABLISHED
echo p200
[ -e "$F/runner_unseen" ] || socket 7 "127.0.0.1:50200" LISTEN
[ -e "$F/work" ] && socket 9 "127.0.0.1:50200->127.0.0.1:60002" ESTABLISHED
[ -e "$F/lsof_rc" ] && exit "$(cat "$F/lsof_rc")"
exit 0
EOF
  cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
url="" data=""
while [ $# -gt 0 ]; do
  case "$1" in
    -d) data=$2; shift 2 ;;
    http*) url=$1; shift ;;
    *) shift ;;
  esac
done
[ -e "$F/api_down" ] && exit 7
case "$url" in
  */api/ps)
    m=""; [ -e "$F/listed" ] && m='{"name":"m:mlx"},'
    echo "{\"models\":[$m{\"name\":\"embeddinggemma:latest\"}]}" ;;
  */api/generate)
    echo "$data" >>"$F/generate.log"
    if [ "$data" = '{"model":"m:mlx","keep_alive":0}' ]; then
      [ -e "$F/unload_fails" ] && exit 22
      [ -e "$F/unload_hangs" ] || rm -f "$F/listed" "$F/runner"
      # A waiting request brought the model back before the first poll.
      if [ -e "$F/unload_replaced" ]; then touch "$F/listed"; echo 555 >"$F/runner"; cp "$F/fresh_mb" "$F/mb"; fi
    elif [ "$data" = '{"model":"m:mlx"}' ]; then
      [ -e "$F/load_fails" ] && exit 22
      [ -e "$F/load_vanishes" ] && exit 0
      [ -e "$F/runner" ] || { touch "$F/listed"; echo 201 >"$F/runner"; cp "$F/fresh_mb" "$F/mb"; }
    else exit 22; fi ;;
  *) exit 6 ;;
esac
EOF
  printf '#!/usr/bin/env bash\necho "$1" >>"$F/sleeps"\n' >"$T/bin/sleep"
  chmod +x "$T/bin/"*
  echo 200 >"$T/runner"
  touch "$T/listed"
  echo 30000 >"$T/mb"
  echo 17000 >"$T/fresh_mb"
  echo 599990 >"$T/cpu" # crosses a minute between two samples
  echo 0 >"$T/cpu_step"
}

run() {
  env -i PATH="$T/bin:$PATH" F="$T" \
    MODEL=m:mlx LIMIT_MB=24576 STATE_DIR="$T/state" OLLAMA_URL=http://127.0.0.1:11434 SERVER_PORT=11434 \
    PS="$T/bin/ps" FOOTPRINT="$T/bin/footprint" LSOF="$T/bin/lsof" SLEEP="$T/bin/sleep" \
    IDLE_SAMPLE_SECONDS=5 IDLE_CPU_HUNDREDTHS=5 UNLOAD_TIMEOUT_SECONDS=10 LOAD_TIMEOUT_SECONDS=300 \
    bash -euo pipefail "$T/script" >"$T/out" 2>"$T/err"
  echo $? >"$T/rc"
}

# Checks one pass; <calls> is what it asked of /api/generate: "unload", "load", "unload load" or "".
check() { # check <name> <rc> <stdout pattern, "" = silent> <stderr pattern, "" = silent> <calls> [<number of sleeps>]
  cases=$((cases + 1))
  local calls sleeps ok=1
  calls=$(sed -e 's/.*keep_alive.*/unload/' -e 's/^{.*/load/' "$T/generate.log" 2>/dev/null | paste -sd' ' -)
  sleeps=$( (cat "$T/sleeps" 2>/dev/null || true) | wc -l | tr -d ' ')
  [ "$(cat "$T/rc")" = "$2" ] || ok=0
  if [ -n "$3" ]; then grep -q -- "$3" "$T/out" || ok=0; elif [ -s "$T/out" ]; then ok=0; fi
  if [ -n "$4" ]; then
    grep -q -- "$4" "$T/err" || ok=0
    [ "$(wc -l <"$T/err")" -eq 1 ] || ok=0
  elif [ -s "$T/err" ]; then ok=0; fi
  [ "$calls" = "$5" ] || ok=0
  [ -z "${6:-}" ] || [ "$sleeps" = "$6" ] || ok=0
  if [ "$ok" = 0 ]; then
    echo "FAIL $1: rc=$(cat "$T/rc") (want $2), calls='$calls' (want '$5'), sleeps=$sleeps (want ${6:-any}), output:"
    sed 's/^/    /' "$T/out" "$T/err"
    fails=$((fails + 1))
  fi
  rm -f "$T/generate.log" "$T/sleeps"
}
end() { rm -rf "$T"; }

setup; echo 24576 >"$T/mb"; run
check "at the limit: silent" 0 "" "" "" 0
end

setup; run
check "above and idle: reloaded" 0 "m:mlx reloaded: footprint 30000 MiB -> 17000 MiB (limit 24576 MiB)" "" "unload load" 1
run
check "after the reload: silent" 0 "" "" "" 0
end

setup; echo 3 >"$T/cpu_step"; touch "$T/client"; run
check "idle runner ticks, idle client connection: reloaded" 0 "reloaded" "" "unload load"
end

setup; touch "$T/work"; run
check "connection to the runner without a client: reloaded" 0 "reloaded" "" "unload load"
end

setup; touch "$T/client" "$T/work"; run
check "above and busy: open request" 0 "" "" "" 0
end

setup; echo 200 >"$T/cpu_step"; run
check "above and busy: CPU time moves" 0 "" "" "" 1
end

setup; touch "$T/client6" "$T/work"; run
check "above and busy: open request over IPv6" 0 "" "" "" 0
end

setup; touch "$T/client_closing" "$T/work"; run
check "client connection not established: reloaded" 0 "reloaded" "" "unload load"
end

setup; touch "$T/conn_late"; run
check "above and busy: request arrives during the sample" 0 "" "" "" 1
end

setup; touch "$T/lsof_empty"; run
check "lsof finds nothing" 1 "" "cannot read the connections" "" 0
end

setup; rm "$T/bin/lsof"; run
check "lsof is missing" 1 "" "cannot read the connections" "" 0
end

setup; touch "$T/server_unseen"; run
check "the server's port is not seen" 1 "" "cannot read the connections" "" 0
end

setup; touch "$T/runner_unseen"; run
check "the runner's port is not seen" 1 "" "cannot read the connections" "" 0
end

setup; echo 134 >"$T/lsof_rc"; run
check "lsof crashes after its output" 1 "" "cannot read the connections" "" 0
end

setup; echo "    phys_footprint: 30 GB" >"$T/footprint_text"; run
check "unreadable footprint" 1 "" "cannot read the footprint of the runner" "" 0
run
check "the same error is logged once" 1 "" "" ""
rm "$T/footprint_text"; echo 100 >"$T/mb"; run
check "a good pass" 0 "" "" ""
echo "" >"$T/footprint_text"; run
check "the error is logged again after a good pass" 1 "" "cannot read the footprint" ""
end

setup; touch "$T/unload_fails"; run
check "unload request fails" 1 "" "unload request for m:mlx failed" "unload"
end

setup; touch "$T/unload_replaced"; run
check "a request brings the model back during the unload" 0 "reloaded: footprint 30000 MiB -> 17000 MiB" "" "unload load" 1
end

setup; touch "$T/unload_hangs"; run
check "unload never finishes" 1 "" "still loaded 10s after" "unload" 6
rm "$T/unload_hangs" "$T/listed" "$T/runner"; run
check "unloaded after the pass gave up: loaded by the next" 0 "loaded again: footprint 17000 MiB" "" "load"
end

setup; touch "$T/unload_hangs"; run
check "unload never finishes, again" 1 "" "still loaded" "unload"
touch "$T/client" "$T/work"; run
check "old runner still busy" 0 "" "" ""
rm "$T/listed" "$T/runner"; run
check "old runner gone after a busy pass: loaded" 0 "loaded again" "" "load"
end

setup; touch "$T/load_fails"; run
check "load fails" 1 "" "loading m:mlx failed" "unload load"
rm "$T/load_fails"; run
check "load fails: the next pass loads" 0 "loaded again: footprint 17000 MiB" "" "load"
end

setup; touch "$T/load_vanishes"; run
check "model does not come back" 1 "" "did not come back" "unload load"
end

setup; touch "$T/load_fails"; run
check "load fails, then a request loads it" 1 "" "loading m:mlx failed" "unload load"
echo 555 >"$T/runner"; touch "$T/listed"; echo 17000 >"$T/mb"; run
check "loaded by a request" 0 "" "" ""
rm "$T/runner" "$T/listed"; run
check "then stopped by hand: not loaded" 1 "" "is not loaded" ""
end

setup; echo 25000 >"$T/fresh_mb"; run
check "still above the limit when fresh" 0 "-> 25000 MiB" "" "unload load"
run
check "no reload loop" 1 "" "right after a load" "" 0
end

setup; rm "$T/runner" "$T/listed"; run
check "model missing: stopped or evicted" 1 "" "m:mlx is not loaded" ""
end

setup; rm "$T/runner"; run
check "model missing: runner died" 1 "" "although the server lists it" ""
run
check "runner died: the next pass loads" 0 "loaded again" "" "load"
end

setup; rm "$T/runner"; run
check "runner died, then stopped by hand" 1 "" "although the server lists it" ""
rm "$T/listed"; run
check "stopped by hand after the runner died: not loaded" 1 "" "m:mlx is not loaded" ""
touch "$T/listed"; run
check "the marker is gone: a new death is reported first" 1 "" "although the server lists it" ""
end

setup; rm "$T/runner"; run
check "runner died, then Ollama stopped" 1 "" "although the server lists it" ""
touch "$T/api_down"; run
check "Ollama stopped" 1 "" "the API does not answer" ""
rm "$T/api_down" "$T/listed"; run
check "Ollama started later: not loaded" 1 "" "m:mlx is not loaded" ""
end

setup; rm "$T/runner"; touch "$T/api_down"; run
check "API down" 1 "" "the API does not answer" ""
end

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
