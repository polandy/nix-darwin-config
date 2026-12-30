#!/usr/bin/env bash
# Usage: modules/macos/pf-allowlist/tests/pf-load.sh — runs pf-load.sh against a fake pfctl and stat.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0

setup() {
  T=$(mktemp -d)
  mkdir "$T/bin" "$T/etc"
  cat >"$T/bin/pfctl" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-a com.apple/ollama -f -") cat >"$F/rules"; [ ! -e "$F/load_fails" ] ;;
  "-s info") echo "Status: $(cat "$F/status")" ;;
  -E) [ ! -e "$F/enable_fails" ] && echo Enabled >"$F/status" ;;
  *) exit 64 ;;
esac
EOF
  # Tests do not run as root: owner and mode of the file and its directory come from here.
  cat >"$T/bin/stat" <<'EOF'
#!/usr/bin/env bash
kind=file; [ -d "$3" ] && kind=dir
case "$2" in
  %u) cat "$F/$kind.owner" ;;
  %a) cat "$F/$kind.mode" ;;
  *) exit 64 ;;
esac
EOF
  chmod +x "$T/bin/"*
  echo 0 | tee "$T/file.owner" >"$T/dir.owner"
  echo 644 >"$T/file.mode"
  echo 755 >"$T/dir.mode"
  echo Enabled >"$T/status"
  printf '# clients\n192.0.2.1   # one\n\n198.51.100.0/24' >"$T/etc/allowed-clients"
}

run() {
  env -i PATH="$T/bin:$PATH" F="$T" PFCTL="$T/bin/pfctl" ANCHOR=com.apple/ollama TABLE=ollama_clients PORT=11434 \
    CLIENTS_FILE="$T/etc/allowed-clients" LOADED_FILE="$T/loaded" \
    bash -euo pipefail <(cat "$here/../clients.sh" "$here/../pf.sh" "${SCRIPT:-$here/../pf-load.sh}") >"$T/out" 2>&1
  echo $? >"$T/rc"
}

expect() { # expect <name> <rc> <clients in the table> <count in the loaded file, "" = not written> <pattern in the log, "" = silent>
  cases=$((cases + 1))
  local bad="" want
  want="table <ollama_clients> const { $3 }
pass in quick on lo0 proto tcp to port 11434
pass in quick proto tcp from <ollama_clients> to port 11434
block return in quick proto tcp to port 11434"
  [ "$(cat "$T/rc")" = "$2" ] || bad="rc=$(cat "$T/rc") (want $2)"
  [ "$(cat "$T/rules")" = "$want" ] || bad="$bad; rules: $(cat "$T/rules")"
  [ "$(cat "$T/loaded" 2>/dev/null)" = "$4" ] || bad="$bad; loaded: $(cat "$T/loaded" 2>/dev/null)"
  if [ -n "$5" ]; then grep -q -- "$5" "$T/out" || bad="$bad; no '$5'"; elif [ -s "$T/out" ]; then bad="$bad; not silent"; fi
  if [ -n "$bad" ]; then
    echo "FAIL $1: $bad, output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
}
end() { rm -rf "$T"; }

setup; run
expect "addresses and CIDRs" 0 "192.0.2.1, 198.51.100.0/24" 2 "loaded com.apple/ollama with 2 client entries"
run
expect "unchanged: silent" 0 "192.0.2.1, 198.51.100.0/24" 2 ""
end

setup; rm "$T/etc/allowed-clients"; run
expect "file missing: loopback only" 0 "" 0 "allowed-clients missing"
end

setup; : >"$T/etc/allowed-clients"; run
expect "file empty: loopback only" 0 "" 0 "with 0 client entries"
end

for unsafe in "file.owner 501" "dir.owner 501" "file.mode 664" "file.mode 646" "dir.mode 775" "dir.mode 777"; do
  setup; echo "${unsafe#* }" >"$T/${unsafe% *}"; run
  expect "unsafe ($unsafe): loopback only" 0 "" 0 "must be owned by root"
  end
done

setup; printf 'any\n2001:db8::1\n192.0.2.1 }\n192.0.2.2\n' >"$T/etc/allowed-clients"; run
expect "invalid entries are skipped" 0 "192.0.2.2" 1 "skipped invalid entry 'any'"
end

setup; printf '192.0.2.256\n192.0.2.1/33\n192.0.2.010\n192.0.2.255/32\n' >"$T/etc/allowed-clients"; run
expect "out of range or leading zero: skipped" 0 "192.0.2.255/32" 1 "skipped invalid entry '192.0.2.256'"
end

setup; touch "$T/load_fails"; run
expect "rules not loaded: no marker" 1 "192.0.2.1, 198.51.100.0/24" "" "pfctl failed to load"
end

setup; echo Disabled >"$T/status"; run
expect "pf off: switched on" 0 "192.0.2.1, 198.51.100.0/24" 2 "loaded"
[ "$(cat "$T/status")" = Enabled ] || { echo "FAIL pf stays off"; fails=$((fails + 1)); }
end

setup; echo Disabled >"$T/status"; touch "$T/enable_fails"; run
expect "pf cannot be switched on: no marker" 1 "192.0.2.1, 198.51.100.0/24" "" "pfctl -E failed"
end

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
