# `worker-authorized-keys`: the one key of fanind's account, bound to the addresses in CLIENTS_FILE; without an address no key. sshd runs it with macOS' bash 3.2, after clients.sh.

[ "${#warnings[@]}" = 0 ] || printf '%s\n' "${warnings[@]}" >&2
if [ "${#clients[@]}" = 0 ]; then
  echo "no address in $CLIENTS_FILE: no key" >&2
  exit 1
fi

from=$(IFS=,; echo "${clients[*]}")
printf 'from="%s",restrict,port-forwarding,permitlisten="%s" %s\n' "$from" "$TUNNEL" "$PUBLIC_KEY"
