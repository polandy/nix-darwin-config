# llm-gpu run <tag> <cmd> [args...]   Run cmd while holding the GPU lock.
# llm-gpu status                      Print "free" (exit 0) or "busy <holder>" (exit 1).
# On wait timeout (LLM_GPU_WAIT) exits 75 (EX_TEMPFAIL, "deferred"), never falls back to the cloud.
lock=${LLM_GPU_LOCK:-@gpuLock@}
usage() {
  echo "usage: llm-gpu run <tag> <cmd> [args...] | llm-gpu status" >&2
  exit 2
}
log() {
  logger -t llm-gpu -- "$*" 2>/dev/null || true
  [ -n "${LLM_GPU_LOG:-}" ] && echo "$(date -Is) $*" >> "$LLM_GPU_LOG"
  echo "llm-gpu: $*" >&2
}
case ${1:-} in
  status)
    exec 9<"$lock" || { echo "no lock file $lock" >&2; exit 2; }
    if flock -n -s 9; then echo free; exit 0; fi
    echo "busy $(head -c 200 "$lock")"; exit 1 ;;
  run)
    [ $# -ge 3 ] || usage
    tag=$2; shift 2
    # Open without truncating: the holder's tag must survive a waiting caller.
    exec 9<>"$lock" || { log "cannot open $lock (member of group @group@? log in again after joining)"; exit 2; }
    if ! flock -w "${LLM_GPU_WAIT:-5400}" 9; then
      log "deferred $tag: GPU busy for ${LLM_GPU_WAIT:-5400}s ($(head -c 200 "$lock"))"
      exit 75
    fi
    printf '%s pid=%s since=%s\n' "$tag" "$$" "$(date -Is)" > "$lock"
    "$@"; rc=$?
    : > "$lock"
    exit "$rc" ;;
  *) usage ;;
esac
