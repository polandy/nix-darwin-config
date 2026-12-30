#!/usr/bin/env bash
# Usage: tests/sshd.sh <100-nix-darwin.conf> <101-authorized-keys.conf> <drop-in of the fanind account> <account> <its tunnelPort> <drop-in of the agent account> — on macOS with sudo, never on a real worker host: a second sshd with these files, where the calling user stands in for the account.
set -euo pipefail
base=$1 keys=$2 dropin=$3 account=$4 tunnel=$5 agent=$6
port=22422
clients=/etc/worker-host/allowed-clients
fails=0
[ ! -e /etc/worker-host ] || { echo "/etc/worker-host exists: not a throwaway machine" >&2; exit 2; }

# Below /tmp: _sshd cannot reach the user's own temporary directory.
work=$(mktemp -d /tmp/sshd-test.XXXXXX)
trap 'sudo pkill -f "$work/sshd_config" || true; kill "${http:-}" 2>/dev/null || true; sudo rm -rf /etc/worker-host "$work"' EXIT

ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fails=$((fails + 1)); }
works() { local name=$1; shift; if "$@" >"$work/out" 2>&1 </dev/null; then ok "$name"; else bad "$name: $(cat "$work/out")"; fi; }
refused() { # refused <name> <pattern in the output> <command>... ; the pattern proves why it failed
  local name=$1 pattern=$2; shift 2
  if "$@" >"$work/out" 2>&1 </dev/null; then bad "$name: allowed"; elif grep -q -- "$pattern" "$work/out"; then ok "$name"; else bad "$name: $(cat "$work/out")"; fi
}

logged() { if grep -q -- "$2" "$work/log"; then ok "$1"; else bad "$1: not in sshd's log"; fi; } # logged <name> <pattern>

ssh-keygen -q -t ed25519 -N "" -f "$work/hostkey"
ssh-keygen -q -t ed25519 -N "" -f "$work/id"
mkdir "$work/conf.d" "$work/without.d"
cp "$base" "$work/conf.d/100-nix-darwin.conf"
cp "$keys" "$work/conf.d/101-authorized-keys.conf"
cp "$work/conf.d/"* "$work/without.d/"
script=$(awk '$1 == "AuthorizedKeysCommand" { print $3 }' "$dropin")
# A key of this test and the calling user in place of the real ones.
sed "s|^\(.*PUBLIC_KEY=\).*|\1'$(cat "$work/id.pub")'|" "$script" >"$work/authorized-keys"
grep -q "$(cut -d' ' -f2 "$work/id.pub")" "$work/authorized-keys" || { echo "the test key is not in the script" >&2; exit 2; }
sed -e "s|$script|$work/authorized-keys|" -e "s/\([[:space:]]\)$account\$/\1$USER/" "$dropin" >"$work/conf.d/110-account.conf"
cp "$agent" "$work/conf.d/111-agent.conf"
for dir in conf.d without.d; do
  printf '%s\n' "Port $port" "ListenAddress 127.0.0.1" "HostKey $work/hostkey" "PidFile none" "Include $work/$dir/*" "MaxSessions 7" "PerSourcePenalties no" "Subsystem sftp /usr/libexec/sftp-server" >"$work/sshd_config.$dir"
done
mv "$work/sshd_config.conf.d" "$work/sshd_config"
# _sshd reads the script.
chmod 755 "$work"

effective() { sudo /usr/sbin/sshd -T -f "$1" -C "user=andy,host=client,addr=192.0.2.1"; }
if [ "$(effective "$work/sshd_config")" = "$(effective "$work/sshd_config.without.d")" ]; then ok "sshd's settings for andy are unchanged"; else bad "sshd's settings for andy changed"; fi

settings=$(sudo /usr/sbin/sshd -T -f "$work/sshd_config" -C "user=agent,host=client,addr=192.0.2.1")
for setting in "allowusers agent" "authenticationmethods publickey" "authorizedkeysfile none" "allowtcpforwarding no" "allowstreamlocalforwarding no"; do
  if grep -qix "$setting" <<<"$settings"; then ok "agent: $setting"; else bad "agent: not $setting"; fi
done

sudo /usr/sbin/sshd -D -e -f "$work/sshd_config" 2>"$work/log" &
python3 -m http.server 22423 --bind 127.0.0.1 >/dev/null 2>&1 &
http=$!
curl -fsS -o /dev/null --retry 20 --retry-delay 1 --retry-connrefused http://127.0.0.1:22423/
for _ in $(seq 20); do nc -z 127.0.0.1 "$port" && break; sleep 1; done

to=(ssh -F /dev/null -p "$port" -i "$work/id" -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ExitOnForwardFailure=yes)
target=$USER@127.0.0.1
allow() { sudo mkdir -p "${clients%/*}"; echo "$1" | sudo tee "$clients" >/dev/null; sudo chmod 644 "$clients"; }

refused "no address file: login" "Permission denied" "${to[@]}" "$target" true
logged "... because the lookup gave no key" "no address in $clients"
allow 192.0.2.1
refused "another address: login" "Permission denied" "${to[@]}" "$target" true
logged "... because of the address" "not from a permitted host"
allow 127.0.0.9/24 # host bits set: the lookup clears them
works "command from the listed address" "${to[@]}" "$target" true
works "reverse tunnel on 127.0.0.1:$tunnel" "${to[@]}" -R "127.0.0.1:$tunnel:127.0.0.1:22423" "$target" curl -fsS "http://127.0.0.1:$tunnel/"
refused "reverse tunnel on another port" "remote port forwarding failed" "${to[@]}" -R "127.0.0.1:$((tunnel + 1)):127.0.0.1:22423" "$target" true
refused "reverse tunnel on every interface" "remote port forwarding failed" "${to[@]}" -R "0.0.0.0:$tunnel:127.0.0.1:22423" "$target" true
refused "reverse tunnel on a socket" "remote port forwarding failed" "${to[@]}" -R "$work/sock:127.0.0.1:22423" "$target" true
refused "connection to a port here (-L, -W)" "administratively prohibited" "${to[@]}" -W 127.0.0.1:22423 "$target"
refused "terminal" "PTY allocation request failed" "${to[@]}" -tt "$target" "test -t 0"

# What worker-check reads as "not a member".
if [[ $(/usr/sbin/dseditgroup -o checkmember -m nobody admin || true) == no* ]]; then ok "dseditgroup says no"; else bad "dseditgroup does not say no"; fi

[ "$fails" = 0 ] || { cat "$work/log"; exit 1; }
