#!/usr/bin/env bash
# Usage: modules/macos/comfyui/tests/check.sh — runs comfyui-check (pf-allowlist/check-lib.sh + check.sh) against fake curl/launchctl/sleep.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0

setup() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/models/vae"
  cat "$here/../../pf-allowlist/check-lib.sh" "$here/../check.sh" >"$T/script"
  cat >"$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
case "${!#}" in
  http://127.0.0.1:8188/system_stats)
    n=$(cat "$F/api_fails" 2>/dev/null || echo 0)
    if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$F/api_fails"; exit 7; fi
    cat "$F/stats" ;;
  *) exit 6 ;;
esac
FAKE
  printf '#!/usr/bin/env bash\necho "	state = not running"\n' >"$T/bin/launchctl"
  printf '#!/usr/bin/env bash\necho "$1" >>"$F/sleeps"\n' >"$T/bin/sleep"
  chmod +x "$T/bin/"*
  echo '{"system":{"comfyui_version":"0.45.4"},"devices":[{"type":"mps"}]}' >"$T/stats"
  echo 1 >"$T/pf.loaded"
  printf 'model a' >"$T/models/vae/a.safetensors"
  echo "$(printf 'model a' | sha256sum | cut -d' ' -f1) vae https://example.org/a.safetensors" >"$T/list"
}

expect() { # expect <name> <rc> <pattern in the output> [<number of sleeps>]
  cases=$((cases + 1))
  local rc=0 sleeps
  env -i PATH="$T/bin:$PATH" F="$T" PF_LOADED_FILE="$T/pf.loaded" PF_JOB=system/org.nixos.comfyui-pf CLIENTS_FILE=/etc/ollama/allowed-clients \
    COMFYUI_URL=http://127.0.0.1:8188 LOG_FILE=/tmp/comfyui.log MODELS_FILE="$T/list" MODELS_DIR="$T/models" WAIT_SECONDS=10 \
    LAUNCHCTL="$T/bin/launchctl" SLEEP="$T/bin/sleep" bash -euo pipefail "$T/script" >"$T/out" 2>&1 || rc=$?
  sleeps=$( (cat "$T/sleeps" 2>/dev/null || true) | wc -l)
  if [ "$rc" != "$2" ] || ! grep -q -- "$3" "$T/out" || [ "$sleeps" -ne "${4:-0}" ]; then
    echo "FAIL $1: rc=$rc (want $2), sleeps=$sleeps (want ${4:-0}), output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup; expect "healthy: API" 0 "ComfyUI 0.45.4"
setup; expect "healthy: allowlist" 0 "pf allowlist loaded: 1 client"
setup; expect "healthy: model" 0 "ok.*vae/a.safetensors"
setup; echo 2 >"$T/api_fails"; expect "waits for the API" 0 "ComfyUI 0.45.4" 2
setup; echo 99 >"$T/api_fails"; expect "API never answers" 1 "does not answer after 10s" 5
setup; echo '{"system":{"comfyui_version":"0.45.4"},"devices":[{"type":"cpu"}]}' >"$T/stats"; expect "no GPU" 1 "runs on cpu"
setup; rm "$T/pf.loaded"; expect "filter not loaded" 1 "FAIL.*not loaded.*"
setup; rm "$T/pf.loaded"; expect "filter not loaded: names its own log" 1 "/var/log/comfyui-pf.log"
setup; echo 0 >"$T/pf.loaded"; expect "no clients" 1 "loopback only"
setup; rm "$T/models/vae/a.safetensors"; expect "model missing" 1 "vae/a.safetensors missing"
setup; echo short >"$T/models/vae/a.safetensors"; expect "model with a wrong hash" 1 "vae/a.safetensors.*wrong hash"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
