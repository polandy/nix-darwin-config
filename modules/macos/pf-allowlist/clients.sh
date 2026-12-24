# Reads the addresses in the host-local CLIENTS_FILE into `clients`; a missing or unsafe file gives none, the reasons are in `warnings`. Put before a script by its Nix module.

warnings=()
warn() { warnings+=("$*"); }
ipv4='^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$'

root_only() { [ "$(stat -c '%u' "$1")" = 0 ] && [ $((0$(stat -c '%a' "$1") & 022)) = 0 ]; }

clients=()
if [ ! -f "$CLIENTS_FILE" ]; then
  warn "$CLIENTS_FILE missing"
elif ! root_only "$CLIENTS_FILE" || ! root_only "$(dirname "$CLIENTS_FILE")"; then
  warn "$CLIENTS_FILE ignored: it and its directory must be owned by root and writable only by root"
else
  while read -r line || [ -n "$line" ]; do
    line=${line%%#*}
    line=${line//[[:space:]]/}
    [ -z "$line" ] && continue
    if [[ $line =~ $ipv4 ]]; then
      clients+=("$line")
    else
      warn "$CLIENTS_FILE: skipped invalid entry '$line'"
    fi
  done <"$CLIENTS_FILE"
fi

