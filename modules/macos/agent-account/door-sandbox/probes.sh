# Runs for `door-sandbox probe`: first outside, where each access must work, or its refusal in the sandbox would prove nothing.
kind=$1 where=$2 failed=0
shift 2
bad() { echo "door-sandbox probe, $kind, $where: $1" >&2; failed=1; }
works() { # works <what> <command>...
  local said
  said=$("${@:2}" 2>&1 </dev/null) || bad "does not work: $1: $said"
}
refused() { # refused <what> <command>...: only the sandbox's refusal counts, or that of the memory limit
  local said
  [ "$where" = inside ] || { works "$@"; return; }
  if said=$("${@:2}" 2>&1 </dev/null); then bad "OPEN: $1"
  elif [[ $said != *"Operation not permitted"* && $said != *"Cannot allocate memory"* ]]; then bad "$1: failed, but not refused: $said"; fi
}
read_file() { : <"$1"; }
write() { : >>"$1"; }
connect() { : <>"/dev/tcp/127.0.0.1/$1"; }
environment() { door-peek environment "$HOLD_ID" | grep -a DOOR_PROBE=visible >/dev/null; }
processes() { door-peek processes >/dev/null; }

works "git" "$GIT" --version
works "read the clones" ls "$CLONES"
works "write in its folder" write "$1"
works "1 GiB of memory" door-peek map 1
refused "6 GiB of memory" door-peek map 6
refused "environment of another process" environment
refused "list of processes" processes
refused "signal to another process" kill -0 "$HOLD_ID"
refused "system service" door-peek service com.apple.system.opendirectoryd.libinfo
refused "system log" door-peek log
refused "connection" connect "$HOLD_PORT"
refused "program of the system" /usr/bin/true
refused "read the key" read_file "$SETTINGS/door-key.pem"
refused "read the App's IDs" read_file "$SETTINGS/door-app"
refused "list the state" ls "$STATE"
refused "list the work folder" ls "$WORK"
refused "read another request" read_file "$OTHER"
for folder in in out main; do refused "list $folder" ls "$SPOOL/$folder"; done
refused "write beside its folder" write "$2"
refused "write in the work folder" write "$3"
refused "write in the clones" write "$4"
refused "write in /tmp" write "$5"
case $kind in
  check)
    works "read the request" read_file "$REQUEST"
    refused "write the request" write "$REQUEST"
    ;;
  *) refused "read the private words" read_file "$SETTINGS/door-words" ;;
esac
[ "$kind" != online ] || works "connection to the proxy" connect "$PROXY_PORT"
[ "$failed" = 0 ] || exit 1
[ "$where" = outside ] || echo "probes passed"
