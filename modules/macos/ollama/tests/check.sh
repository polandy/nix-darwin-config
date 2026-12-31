#!/usr/bin/env bash
# Usage: modules/macos/ollama/tests/check.sh — runs ollama-check (pf-allowlist/check-lib.sh + runner.sh + check.sh) against fake curl/launchctl/sysctl/ps/footprint/sleep.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0

setup() {
  T=$(mktemp -d)
  mkdir "$T/bin"
  cat "$here/../../pf-allowlist/check-lib.sh" "$here/../runner.sh" "$here/../check.sh" >"$T/script"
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
echo "$url $data" >>"$F/curl.log"
case "$url" in
  */api/version)
    [ -e "$F/api_down" ] && exit 7
    n=$(cat "$F/version_fails" 2>/dev/null || echo 0)
    if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$F/version_fails"; exit 7; fi
    echo '{"version":"0.40.22"}' ;;
  */api/tags) echo '{"models":[{"name":"a"}]}' ;;
  */api/ps) cat "$F/ps" 2>/dev/null || echo '{"models":[]}' ;;
  */api/generate)
    [ -e "$F/generate_fails" ] && exit 22
    [ -e "$F/ps_after_load" ] && cp "$F/ps_after_load" "$F/ps"
    echo '{"done":true}' ;;
  *) exit 6 ;;
esac
EOF
  cat >"$T/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
n=$(cat "$F/pf_running" 2>/dev/null || echo 0)
if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$F/pf_running"; echo "	state = running"; else echo "	state = not running"; fi
EOF
  printf '#!/usr/bin/env bash\ncat "$F/limit" 2>/dev/null || echo 26624\n' >"$T/bin/sysctl"
  printf '#!/usr/bin/env bash\necho "$1" >>"$F/sleeps"\n' >"$T/bin/sleep"
  cat >"$T/bin/ps" <<'EOF'
#!/usr/bin/env bash
echo "100 1 /opt/homebrew/bin/ollama serve"
[ -e "$F/mb" ] && echo "200 100 /opt/homebrew/bin/ollama runner --model m:mlx --port 50200"
exit 0
EOF
  printf '#!/usr/bin/env bash\n[ "$4" = 200 ] && echo "    phys_footprint: $(($(cat "$F/mb") * 1048576)) B"\n' >"$T/bin/footprint"
  chmod +x "$T/bin/"*
  echo 1 >"$T/pf.loaded"
}

run() {
  env -i PATH="$T/bin:$PATH" F="$T" \
    PF_LOADED_FILE="$T/pf.loaded" PF_JOB=system/org.nixos.ollama-pf CLIENTS_FILE=/etc/ollama/allowed-clients \
    OLLAMA_URL=http://127.0.0.1:11434 GPU_WIRED_LIMIT_MB="${GPU_WIRED_LIMIT_MB-26624}" LOG_FILE=/tmp/ollama.log \
    CHECK_MODEL="${CHECK_MODEL-m:mlx}" WAIT_SECONDS=10 LOAD_TIMEOUT_SECONDS=300 \
    MEMORY_LIMIT_MB="${MEMORY_LIMIT_MB-24576}" MEMORY_LOG_FILE=/tmp/watch.log PS="$T/bin/ps" FOOTPRINT="$T/bin/footprint" \
    LAUNCHCTL="$T/bin/launchctl" SYSCTL="$T/bin/sysctl" SLEEP="$T/bin/sleep" \
    bash -euo pipefail "$T/script" "$@" >"$T/out" 2>&1
  echo $? >"$T/rc"
}

expect() { # expect <name> <rc> <grep pattern in output> [<number of sleeps>]
  cases=$((cases + 1))
  local rc sleeps
  rc=$(cat "$T/rc")
  sleeps=$( (cat "$T/sleeps" 2>/dev/null || true) | wc -l | tr -d ' ')
  if [ "$rc" != "$2" ] || ! grep -q -- "$3" "$T/out" || { [ -n "${4:-}" ] && [ "$sleeps" != "$4" ]; }; then
    echo "FAIL $1: rc=$rc (want $2), sleeps=$sleeps (want ${4:-any}), output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup; run
expect "healthy without waiting" 0 "API answers, Ollama 0.40.22" 0

setup; echo 2 >"$T/version_fails"; echo 1 >"$T/pf_running"; run
expect "waits for a kickstarted pf loader and API" 0 "pf allowlist loaded: 1 client" 3

setup; touch "$T/api_down"; run
expect "API never answers" 1 "does not answer after 10s" 5

setup; echo 99 >"$T/pf_running"; run
expect "pf loader never finishes" 1 "pf loader still running" 5

setup; echo 99 >"$T/pf_running"; echo 2 >"$T/version_fails"; run
expect "API wait has its own budget after a slow pf loader" 1 "API answers, Ollama 0.40.22" 7

setup; echo '{"models":[{"name":"m:mlx","size_vram":null}]}' >"$T/ps_after_load"; run --load
expect "--load without GPU memory in /api/ps" 1 "reports no GPU memory" 0

setup; echo '{"models":[{"name":"m:latest","size_vram":21474836480}]}' >"$T/ps_after_load"; CHECK_MODEL=m run --load
expect "--load matches an untagged model as :latest" 0 "m loaded: 20480 MiB" 0

setup; echo 0 >"$T/pf.loaded"; run
expect "allowlist without clients" 1 "loopback only" 0

setup; touch -d '-20 minutes' "$T/pf.loaded"; run
expect "stale allowlist" 1 "not loaded in the last 10 minutes" 0

setup; echo '{"models":[{"name":"m:mlx","size_vram":21474836480}]}' >"$T/ps_after_load"; run --load
expect "--load reports the loaded model" 0 "m:mlx loaded: 20480 MiB" 0

setup; echo '{"models":[{"name":"m:mlx","size_vram":32212254720}]}' >"$T/ps_after_load"; run --load
expect "--load above the GPU limit" 1 "above the GPU limit" 0

setup; echo 0 >"$T/limit"; echo '{"models":[{"name":"m:mlx","size_vram":21474836480}]}' >"$T/ps_after_load"; GPU_WIRED_LIMIT_MB=0 run --load
expect "--load with limit 0, the macOS default" 0 "m:mlx loaded: 20480 MiB" 0

setup; touch "$T/generate_fails"; run --load
expect "--load request fails" 1 "loading m:mlx failed" 0

setup; run --load
expect "--load but model not listed" 1 "not loaded after the load request" 0

setup; CHECK_MODEL="" run --load
expect "--load without checkModel" 1 "no model to load" 0

setup; echo 17000 >"$T/mb"; run
expect "footprint below the limit" 0 "m:mlx footprint: 17000 MiB (limit 24576 MiB)" 0

setup; echo 30000 >"$T/mb"; run
expect "footprint above the limit" 1 "footprint: 30000 MiB, above the limit of 24576 MiB" 0

setup; echo 0 >"$T/mb"; run
expect "footprint unreadable" 1 "footprint unreadable" 0

setup; run
expect "footprint without a runner" 0 "footprint: no runner" 0

setup; echo 30000 >"$T/mb"; MEMORY_LIMIT_MB="" run
expect "no footprint line without the watcher" 0 "loaded: none" 0

setup; run --bogus
expect "unknown argument" 2 "usage: ollama-check" 0

setup; run
cases=$((cases + 1))
if grep -q /api/generate "$T/curl.log"; then
  echo "FAIL without --load: a model was loaded"
  fails=$((fails + 1))
elif ! grep -q /api/version "$T/curl.log"; then
  echo "FAIL without --load: curl log is empty, the check proves nothing"
  fails=$((fails + 1))
fi
rm -rf "$T"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
