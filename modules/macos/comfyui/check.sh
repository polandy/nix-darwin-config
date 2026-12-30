# `comfyui-check`: health check of the ComfyUI daemon and its models (docs/user/comfyui.md); expected values come from my.comfyui via runtimeEnv.

check_allowlist

stats=""
# shellcheck disable=SC2329 # called through wait_until
api_up() { stats=$(curl -fsS --max-time 5 "$COMFYUI_URL/system_stats"); }

if wait_until api_up; then
  pass "API answers, ComfyUI $(jq -r .system.comfyui_version <<<"$stats")"
  device=$(jq -r '.devices[0].type' <<<"$stats")
  if [ "$device" = mps ]; then
    pass "runs on the GPU"
  else
    fail "runs on $device, not on the GPU" "head -50 $LOG_FILE"
  fi
else
  fail "API on $COMFYUI_URL does not answer after ${WAIT_SECONDS}s" "tail $LOG_FILE; sudo launchctl kickstart -k system/org.nixos.comfyui"
fi

while read -r hash folder url; do
  name=$folder/${url##*/}
  if [ ! -e "$MODELS_DIR/$name" ]; then
    fail "model $name missing" "comfyui-models"
  elif sha256sum -c --status <<<"$hash  $MODELS_DIR/$name"; then
    pass "model $name"
  else
    fail "model $name has a wrong hash" "move it away, then comfyui-models"
  fi
done <"$MODELS_FILE"

exit "$failed"
