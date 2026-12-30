#!/usr/bin/env bash
# Usage: modules/macos/worker-host/tests/authorized-keys.sh — runs authorized-keys.sh against a fake stat.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
KEY=(PUBLIC_KEY="ssh-ed25519 AAAA fanind")

setup() {
  T=$(mktemp -d)
  mkdir "$T/bin" "$T/etc"
  # Tests do not run as root: owner and mode of the file and its directory come from here.
  cat >"$T/bin/stat" <<'EOF'
#!/usr/bin/env bash
kind=file; [ -d "$3" ] && kind=dir
case "$3" in */authorized-key) [ ! -e "$F/key.$2" ] || { cat "$F/key.$2"; exit; } ;; esac
case "$2" in
  %Y) [ ! -e "$F/no_time" ] || exit 1; echo $(($(date +%s) - $(cat "$F/age"))) ;;
  %u) cat "$F/$kind.owner" ;;
  %a) cat "$F/$kind.mode" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$T/bin/stat"
  echo 0 | tee "$T/file.owner" >"$T/dir.owner"
  echo 644 >"$T/file.mode"
  echo 755 >"$T/dir.mode"
  printf '# the control host\n192.0.2.1   # one\n\n198.51.100.0/24' >"$T/etc/allowed-clients"
}

expect() { # expect <name> <rc> <stdout> <pattern in stderr, "" = silent>
  cases=$((cases + 1))
  local bad="" rc=0
  env -i PATH="$T/bin:$PATH" F="$T" CLIENTS_FILE="$T/etc/allowed-clients" KEY_OPTIONS='restrict,port-forwarding,permitlisten="127.0.0.1:7421"' "${KEY[@]}" \
    bash -euo pipefail <(cat "$here/../../pf-allowlist/clients.sh" "$here/../authorized-keys.sh") >"$T/out" 2>"$T/err" || rc=$?
  [ "$rc" = "$2" ] || bad="rc=$rc (want $2)"
  [ "$(cat "$T/out")" = "$3" ] || bad="$bad; stdout: $(cat "$T/out")"
  if [ -n "$4" ]; then grep -q -- "$4" "$T/err" || bad="$bad; no '$4'"; elif [ -s "$T/err" ]; then bad="$bad; not silent"; fi
  if [ -n "$bad" ]; then
    echo "FAIL $1: $bad, stderr:"
    sed 's/^/    /' "$T/err"
    fails=$((fails + 1))
  fi
  rm -rf "$T"
}

setup
expect "key bound to the addresses" 0 'from="192.0.2.1,198.51.100.0/24",restrict,port-forwarding,permitlisten="127.0.0.1:7421" ssh-ed25519 AAAA fanind' ""

setup; rm "$T/etc/allowed-clients"
expect "file missing: no key" 1 "" "allowed-clients missing"

setup; : >"$T/etc/allowed-clients"
expect "file empty: no key" 1 "" "no address in"

for unsafe in "file.owner 501" "dir.owner 501" "file.mode 664" "file.mode 646" "dir.mode 775" "dir.mode 777"; do
  setup; echo "${unsafe#* }" >"$T/${unsafe% *}"
  expect "unsafe ($unsafe): no key" 1 "" "must be owned by root"
done

setup; printf '*\n2001:db8::1\n192.0.2.1",command="x\n!192.0.2.3\n' >"$T/etc/allowed-clients"
expect "only invalid entries: no key" 1 "" "skipped invalid entry '\*'"

setup; printf '*\n192.0.2.2\n' >"$T/etc/allowed-clients"
expect "invalid entries are skipped" 0 'from="192.0.2.2",restrict,port-forwarding,permitlisten="127.0.0.1:7421" ssh-ed25519 AAAA fanind' "skipped invalid entry '\*'"

setup; printf '192.0.2.77/24\n198.51.100.7/30\n203.0.113.9/32\n' >"$T/etc/allowed-clients"
expect "host bits are cleared, sshd refuses them" 0 'from="192.0.2.0/24,198.51.100.4/30,203.0.113.9/32",restrict,port-forwarding,permitlisten="127.0.0.1:7421" ssh-ed25519 AAAA fanind' ""

# The agent's account: the key is host-local too, and counts only while the pf rule is known to stand.
setup_agent() {
  setup
  KEY=(PUBLIC_KEY_FILE="$T/etc/authorized-key" READY_FILE="$T/loaded" READY_SECONDS=300)
  printf '# the control host\nssh-ed25519 AAAAC3+/x= me@host\n' >"$T/etc/authorized-key"
  echo 60 >"$T/age"
  touch "$T/loaded"
}
bound='from="192.0.2.1,198.51.100.0/24",restrict,port-forwarding,permitlisten="127.0.0.1:7421"'

setup_agent
expect "key file: type and key, no comment" 0 "$bound ssh-ed25519 AAAAC3+/x=" ""

setup_agent; printf 'sk-ssh-ed25519@openssh.com AAAA' >"$T/etc/authorized-key"
expect "key file without a final newline" 0 "$bound sk-ssh-ed25519@openssh.com AAAA" ""

setup_agent; rm "$T/etc/authorized-key"
expect "key file missing: no key" 1 "" "authorized-key missing"

for content in "" "command=\"x\" ssh-ed25519 AAAA" "ssh-ed25519" "ssh-ed25519 AA\"AA"; do
  setup_agent; echo "$content" >"$T/etc/authorized-key"
  expect "key file with '$content': no key" 1 "" "no public key in"
done

for unsafe in "%u 501" "%a 664" "%a 646"; do
  setup_agent; echo "${unsafe#* }" >"$T/key.${unsafe% *}"
  expect "unsafe key file ($unsafe): no key" 1 "" "authorized-key ignored"
done

setup_agent; rm "$T/loaded"
expect "rule never loaded: no key" 1 "" "loaded missing or older than 300 s"

setup_agent; echo 301 >"$T/age"
expect "rule not confirmed lately: no key" 1 "" "loaded missing or older than 300 s"

setup_agent; touch "$T/no_time"
expect "file gone before its time is read: no key" 1 "" "loaded missing or older than 300 s"

setup_agent; rm "$T/etc/allowed-clients"
expect "key file, but no address: no key" 1 "" "no address in"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
