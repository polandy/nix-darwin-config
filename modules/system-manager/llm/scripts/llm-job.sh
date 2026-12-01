# llm-job <name>: runs @jobsDir@/<name>.env; run.sh and stella-task.sh take the GPU lock per run.

die() { echo "llm-job: $*" >&2; exit 2; }
[[ $(id -un) == @agentUser@ ]] || die "must run as @agentUser@"
name=${1:-}
[[ $name =~ ^[a-z0-9-]{1,48}$ ]] || die "invalid job name: $name"
: "${JOB:?JOB missing in @jobsDir@/$name.env}"

case $JOB in
  bench)
    : "${SERIES:?SERIES missing}"
    bench=${BENCH_DIR:-@agentDir@/coding-model-bench}
    [[ -x $bench/bench/series.sh ]] || die "no bench clone: $bench"
    read -ra series <<< "$SERIES"
    export SANDBOX=1
    exec "$bench/bench/series.sh" "${series[@]}" ;;
  pilot)
    pilot=${PILOT_DIR:-@agentDir@/ai-sandbox}/pilot/pilot.sh
    [[ -x $pilot ]] || die "no ai-sandbox clone: $pilot"
    exec "$pilot" "${MODEL:-@pilotModel@}" ;;
  *) die "unknown job kind: $JOB" ;;
esac
