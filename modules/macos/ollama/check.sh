# `ollama-check`: health check of the Ollama daemon; expected values come from my.ollama via runtimeEnv.

failed=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() {
  printf '  \033[31mFAIL\033[0m  %s\n' "$1"
  [ -n "${2:-}" ] && printf '        -> %s\n' "$2"
  failed=1
}

if [ -n "$GPU_WIRED_LIMIT_MB" ]; then
  limit=$(/usr/sbin/sysctl -n iogpu.wired_limit_mb 2>/dev/null || echo "?")
  if [ "$limit" = "$GPU_WIRED_LIMIT_MB" ]; then
    pass "iogpu.wired_limit_mb = $limit"
  else
    fail "iogpu.wired_limit_mb = $limit, expected $GPU_WIRED_LIMIT_MB" "sudo launchctl kickstart system/org.nixos.gpu-wired-limit"
  fi
fi

if [ -n "$PF_LOADED_FILE" ]; then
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

if version=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/version" | jq -er .version); then
  pass "API answers, Ollama $version"
else
  fail "API on $OLLAMA_URL does not answer" "tail $LOG_FILE; sudo launchctl kickstart -k system/org.nixos.ollama"
fi

if models=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/tags" | jq -er '.models | length'); then
  if [ "$models" -gt 0 ]; then
    pass "$models models installed"
  else
    fail "no models installed" "ollama pull <model>"
  fi
fi

if loaded=$(curl -fsS --max-time 5 "$OLLAMA_URL/api/ps" | jq -r '[.models[] | "\(.name) (\(.size_vram / 1073741824 | floor) GiB)"] | join(", ")'); then
  pass "loaded: ${loaded:-none}"
fi

exit "$failed"
