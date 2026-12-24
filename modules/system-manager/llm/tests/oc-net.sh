#!/usr/bin/env bash
# Usage: oc-net.sh <oc-net> <base.filter>
# Without a grant the allow list is empty: oc-net must still render it and tinyproxy must refuse everything.
set -euo pipefail
oc_net=$1 base=$2
fail=0
mkdir -p bin net grants
printf '#!%s\n' "$BASH" | tee bin/logger bin/systemctl >/dev/null
chmod +x bin/*
export PATH=$PWD/bin:$PATH
cp "$base" net/base.filter
sed -e "s|^readonly NET=.*|readonly NET=$PWD/net|" -e "s|^readonly GRANTS=.*|readonly GRANTS=$PWD/grants|" \
  -e '/^(( EUID == 0 ))/d' "$oc_net" >oc-net

bash ./oc-net reset --no-reload || { echo "FAIL oc-net reset"; exit 1; }
[[ ! -s net/proxy.filter ]] || { echo "FAIL allow list not empty:"; cat net/proxy.filter; fail=1; }

printf '%s\n' "Port 3128" "Listen 127.0.0.1" "Allow 127.0.0.1" "ConnectPort 443" \
  "Filter \"$PWD/net/proxy.filter\"" "FilterType fnmatch" "FilterDefaultDeny Yes" >tinyproxy.conf
tinyproxy -d -c tinyproxy.conf >tinyproxy.log 2>&1 &
trap 'kill $(jobs -p) 2>/dev/null || true' EXIT
for host in openrouter.ai registry.npmjs.org example.org; do
  code=$(curl -s --retry 50 --retry-connrefused --retry-delay 1 -o /dev/null -w '%{http_connect}' -x http://127.0.0.1:3128 "https://$host/" || true)
  [[ $code == 403 ]] || { echo "FAIL $host: expected 403 from the proxy, got $code"; cat tinyproxy.log; fail=1; }
done

if [[ $fail == 0 ]]; then echo "oc-net: all checks passed"; fi
exit $fail
