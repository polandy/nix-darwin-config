#!/usr/bin/env bash
# Usage: oc-sandbox-key.sh <oc-sandbox> <key file>
# Runs oc-sandbox with a stub bwrap that records arguments and data fds: the key must be in none.
set -euo pipefail
sandbox=$1 keyfile=$2
fail=0
bad() { echo "FAIL $*"; fail=1; }

mkdir -p bin srv/skipper-cd/.git run home
sed -n 's/^readonly AGENT=//p' "$sandbox" >agent
printf '#!%s\ncat agent\n' "$BASH" >bin/id
printf '#!%s\nexit "$(cat active)"\n' "$BASH" >bin/systemctl
cat >bin/bwrap <<EOF
#!$BASH
printf '%s\n' "\$@" >args
for fd in 3 4 5; do
  if [[ -e /dev/fd/\$fd ]]; then cat <&\$fd; fi
done >data
EOF
chmod +x bin/*
export PATH=$PWD/bin:$PATH
python3 -c 'import socket,sys; [socket.socket(socket.AF_UNIX).bind(p) for p in sys.argv[1:]]' run/api.sock run/ollama.sock run/proxy.sock

grep -qF "$keyfile" "$sandbox" && bad "oc-sandbox names the key file"
# Host paths move below the build directory, which has no /bin/bash; the TTY check depends on the builder's kernel.
sed -e "s|^readonly AGENT_HOME=.*|readonly AGENT_HOME=$PWD/home|" \
  -e "s|^readonly SRV=.*|readonly SRV=$PWD/srv|" \
  -e "s|^readonly PROXY_DIR=.*|readonly PROXY_DIR=$PWD/run|" \
  -e "s|^readonly OPENROUTER_SOCK=.*|readonly OPENROUTER_SOCK=$PWD/run/api.sock|" \
  -e 's|\$("\$OC_CONFIG"|$(bash "$OC_CONFIG"|' \
  -e '/legacy_tiocsti) == 0/d' "$sandbox" >oc-sandbox
local_model=$(grep -o 'ollama/[a-z0-9-]\+' "$sandbox" | sort | sed -n 1p)
run() { rm -f args data; bash ./oc-sandbox skipper-cd "$@" >out 2>&1; }

echo 0 >active
echo prompt | run --run || { bad "cloud run"; cat out; exit 1; }
grep -qxF "$PWD/run/api.sock" args || bad "cloud run lacks the OpenRouter socket"
grep -qxF "$PWD/run/ollama.sock" args && bad "cloud run has the Ollama socket"
grep -qi 'openrouter-key\|OPENROUTER_API_KEY\|apikey' args && bad "cloud run passes a key"
grep -q 'prompt$' data || bad "stub bwrap did not read the data fds"
grep -qi 'apiKey' data && bad "opencode config carries a key"

echo prompt | run --run --model "$local_model" || { bad "local run"; cat out; exit 1; }
grep -qxF "$PWD/run/api.sock" args && bad "local run has the OpenRouter socket"
echo true | run --script || { bad "--script"; cat out; exit 1; }
grep -qxF "$PWD/run/api.sock" args && bad "--script has the OpenRouter socket"

# Without the proxy (no key file) a cloud run stops with a hint, everything else still starts.
echo 3 >active
if echo prompt | run --run; then bad "cloud run started without the proxy"; fi
grep -q 'journalctl -u oc-openrouter' out || { bad "no hint at the proxy's journal"; cat out; }
echo prompt | run --run --model "$local_model" || bad "local run needs the proxy"
echo true | run --script || bad "--script needs the proxy"

if [[ $fail == 0 ]]; then echo "oc-sandbox-key: all checks passed"; fi
exit $fail
