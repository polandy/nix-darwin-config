# The one key of an account, bound to the addresses in CLIENTS_FILE; without an address no key. sshd runs it with macOS' bash 3.2, after clients.sh.

refuse() {
  echo "$1: no key" >&2
  exit 1
}

[ "${#warnings[@]}" = 0 ] || printf '%s\n' "${warnings[@]}" >&2
[ "${#clients[@]}" != 0 ] || refuse "no address in $CLIENTS_FILE"

# Set where the login depends on a job that renews this file.
if [ -n "${READY_FILE:-}" ]; then
  [ -e "$READY_FILE" ] && [ $(($(date +%s) - $(stat -c '%Y' "$READY_FILE"))) -le "$READY_SECONDS" ] ||
    refuse "$READY_FILE missing or older than $READY_SECONDS s"
fi

if [ -n "${PUBLIC_KEY_FILE:-}" ]; then
  [ -f "$PUBLIC_KEY_FILE" ] || refuse "$PUBLIC_KEY_FILE missing"
  { root_only "$PUBLIC_KEY_FILE" && root_only "$(dirname "$PUBLIC_KEY_FILE")"; } ||
    refuse "$PUBLIC_KEY_FILE ignored, it and its directory must be owned by root and writable only by root"
  # Type and key only: options in the file would widen KEY_OPTIONS.
  valid='^(ssh|ecdsa|sk)-[a-z0-9@.-]+ [A-Za-z0-9+/]+=*$'
  PUBLIC_KEY=""
  while read -r type key _ || [ -n "$type" ]; do
    if [[ "$type $key" =~ $valid ]]; then
      PUBLIC_KEY="$type $key"
      break
    fi
  done <"$PUBLIC_KEY_FILE"
  [ -n "$PUBLIC_KEY" ] || refuse "no public key in $PUBLIC_KEY_FILE"
fi

from=$(IFS=,; echo "${clients[*]}")
printf 'from="%s",%s %s\n' "$from" "$KEY_OPTIONS" "$PUBLIC_KEY"
