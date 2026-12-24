# Reads the addresses in the host-local CLIENTS_FILE into `clients`; a missing or unsafe file gives none, the reasons are in `warnings`. Put before a script by its Nix module.

warnings=()
warn() { warnings+=("$*"); }
octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
ipv4="^$octet\\.$octet\\.$octet\\.$octet(/(3[0-2]|[12]?[0-9]))?$"

root_only() { [ "$(stat -c '%u' "$1")" = 0 ] && [ $((0$(stat -c '%a' "$1") & 022)) = 0 ]; }

# Clears the host bits of the CIDR just matched: sshd refuses the whole list over one with host bits.
network() {
  local m=("${BASH_REMATCH[@]}") ip
  ip=$(((m[1] << 24 | m[2] << 16 | m[3] << 8 | m[4]) & (0xffffffff << (32 - m[6]))))
  echo "$((ip >> 24 & 255)).$((ip >> 16 & 255)).$((ip >> 8 & 255)).$((ip & 255))/${m[6]}"
}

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
      [ -z "${BASH_REMATCH[5]}" ] || line=$(network)
      clients+=("$line")
    else
      warn "$CLIENTS_FILE: skipped invalid entry '$line'"
    fi
  done <"$CLIENTS_FILE"
fi

