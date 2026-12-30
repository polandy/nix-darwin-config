# `go-cache-limit`: empties this account's Go build cache once it is above $LIMIT_GB GiB (docs/user/ammi.md).

export GOTOOLCHAIN=local

log() { echo "$(date '+%F %T') go-cache-limit: $*"; }
die() { log "$*" >&2; exit 1; }
size() { local out; out=$(du -sk "$dir") || return 1; echo "${out%%[!0-9]*}"; }
gib() { echo "$(($1 / 1048576)).$(($1 % 1048576 * 10 / 1048576)) GiB"; }

dir=$(go env GOCACHE) || die "go env GOCACHE failed"
case $dir in
  "" | off) die "refusing GOCACHE='$dir'" ;;
esac
[ -d "$dir" ] || { log "$dir does not exist, nothing to do"; exit 0; }

before=$(size) || die "du failed on $dir"
if [ "$before" -le $((LIMIT_GB * 1048576)) ]; then
  log "$(gib "$before"), limit $LIMIT_GB GiB: nothing to do"
  exit 0
fi

rc=0
"$PGREP" -u "$(id -u)" -x 'go|compile|link' >/dev/null || rc=$?
case $rc in
  0) log "$(gib "$before"), limit $LIMIT_GB GiB: skipped, a Go build runs"; exit 0 ;;
  1) ;;
  *) die "pgrep failed (exit $rc), nothing deleted" ;;
esac

GOCACHE=$dir go clean -cache || die "go clean -cache failed at $(gib "$before")"
after=$(size) || die "du failed on $dir after go clean"
log "emptied: $(gib "$before") -> $(gib "$after")"
