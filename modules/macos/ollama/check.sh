# `ollama-check [--load]`: health check of the Ollama daemon (docs/user/ammi.md); expected values come from my.ollama via runtimeEnv.

load=0
case "${1:-}" in
  --load) load=1 ;;
  "") ;;
  *)
    echo "usage: ollama-check [--load]" >&2
    exit 2
    ;;
esac

failed=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() {
  printf '  \033[31mFAIL\033[0m  %s\n' "$1"
  [ -n "${2:-}" ] && printf '        -> %s\n' "$2"
  failed=1
}

wait_until() {
  local waited=0
  while ! "$@"; do
    [ "$waited" -ge "$WAIT_SECONDS" ] && return 1
    "$SLEEP" 2
    waited=$((waited + 2))
  done
}

if [ -n "$GPU_WIRED_LIMIT_MB" ]; then
  limit=$("$SYSCTL" -n iogpu.wired_limit_mb 2>/dev/null || echo "?")
  if [ "$limit" = "$GPU_WIRED_LIMIT_MB" ]; then
    pass "iogpu.wired_limit_mb = $limit"
  else
    fail "iogpu.wired_limit_mb = $limit, expected $GPU_WIRED_LIMIT_MB" "sudo launchctl kickstart system/org.nixos.gpu-wired-limit"
  fi
fi

# shellcheck disable=SC2329 # called through wait_until
pf_idle() {
  local job
  job=$("$LAUNCHCTL" print "$PF_JOB" 2>/dev/null || true)
  ! grep -q 'state = running' <<<"$job"
}

if [ -n "$PF_LOADED_FILE" ]; then
  wait_until pf_idle || fail "pf loader still running after ${WAIT_SECONDS}s" "cat /var/log/ollama-pf.log"
  if [ -f "$PF_LOADED_FILE" ] && [ $(($(date +%s) - $(stat -c %Y "$PF_LOADED_FILE"))) -lt 600 ]; then
    clients=$(cat "$PF_LOADED_FILE")
    if [ "${clients:-0}" -gt 0 ]; then
      pass "pf allowlist loaded: $clients client entries (last $(date -r "$PF_LOADED_FILE" +%H:%M))"
    else
      fail "pf allowlist loaded without clients: loopback only" "check $CLIENTS_FILE and /var/log/ollama-pf.log"
    fi
  else
    fail "pf allowlist not loaded in the last 10 minutes" "cat /var/log/ollama-pf.log; sudo launchctl kickstart system/org.nixos.ollama-pf"
  fi
fi

version=""
# shellcheck disable=SC2329 # called through wait_until
api_up() { version=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/version" | jq -er .version); }

if wait_until api_up; then
  pass "API answers, Ollama $version"
else
  fail "API on $OLLAMA_URL does not answer after ${WAIT_SECONDS}s" "tail $LOG_FILE; sudo launchctl kickstart -k system/org.nixos.ollama"
fi

if [ -n "$version" ] && models=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/tags" | jq -er '.models | length'); then
  if [ "$models" -gt 0 ]; then
    pass "$models models installed"
  else
    fail "no models installed" "ollama pull <model>"
  fi
fi

# A generate request without a prompt returns once the model is loaded.
if [ "$load" = 1 ] && [ -n "$version" ]; then
  if [ -z "$CHECK_MODEL" ]; then
    fail "--load: no model to load" "set my.ollama.defaultModel"
  elif ! curl -fsS --max-time "$LOAD_TIMEOUT_SECONDS" "$OLLAMA_URL/api/generate" \
    -d "$(jq -nc --arg m "$CHECK_MODEL" '{model: $m}')" >/dev/null; then
    fail "loading $CHECK_MODEL failed" "tail $LOG_FILE"
  else
    vram=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/ps" | jq -r --arg m "$CHECK_MODEL" '.models[] | select(.name == $m or .name == $m + ":latest") | .size_vram')
    if [ -z "$vram" ]; then
      fail "$CHECK_MODEL not loaded after the load request" "tail $LOG_FILE"
    elif ! [[ $vram =~ ^[0-9]+$ ]]; then
      fail "$CHECK_MODEL loaded, but /api/ps reports no GPU memory ($vram)" "tail $LOG_FILE"
    else
      mb=$((vram / 1048576))
      if [ -n "$GPU_WIRED_LIMIT_MB" ] && [ "$mb" -gt "$GPU_WIRED_LIMIT_MB" ]; then
        fail "$CHECK_MODEL uses $mb MiB, above the GPU limit of $GPU_WIRED_LIMIT_MB MiB" "lower contextLength or raise my.headless.gpuWiredLimitMb"
      else
        pass "$CHECK_MODEL loaded: $mb MiB of GPU memory"
      fi
    fi
  fi
fi

if [ -n "$MEMORY_LIMIT_MB" ] && [ -n "$CHECK_MODEL" ]; then
  read -r runner _ <<<"$(find_runner "$CHECK_MODEL" || true)"
  if [ -z "$runner" ]; then
    pass "$CHECK_MODEL footprint: no runner (limit $MEMORY_LIMIT_MB MiB)"
  elif ! mb=$(footprint_mb "$runner"); then
    fail "$CHECK_MODEL footprint unreadable" "$FOOTPRINT -f bytes -p $runner"
  elif [ "$mb" -gt "$MEMORY_LIMIT_MB" ]; then
    fail "$CHECK_MODEL footprint: $mb MiB, above the limit of $MEMORY_LIMIT_MB MiB" "ollama-memory-watch reloads it once it is idle; tail $MEMORY_LOG_FILE"
  else
    pass "$CHECK_MODEL footprint: $mb MiB (limit $MEMORY_LIMIT_MB MiB)"
  fi
fi

if [ -n "$version" ] && loaded=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/ps" | jq -r '[.models[] | "\(.name) (\(.size_vram / 1073741824 | floor) GiB)"] | join(", ")'); then
  pass "loaded: ${loaded:-none}"
fi

exit "$failed"
