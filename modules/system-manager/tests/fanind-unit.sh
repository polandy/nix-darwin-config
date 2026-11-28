#!/usr/bin/env bash
# Usage: fanind-unit.sh <system-manager output>  (e.g. nix build .#systemConfigs.coolermaster)
set -euo pipefail

unit=$(jq -er '."fanind.service".storePath' "$1/services/services.json")
fail=0
want() {
  grep -qxF -- "$1" "$unit" || { echo "FAIL: $unit lacks: $1"; fail=1; }
}

want 'ExecStart=/home/andy/.local/share/fanin/bin/fanind --config /home/andy/.config/fanin'
want 'EnvironmentFile=/home/andy/.config/fanin/fanind.env'
want 'Environment="PATH=/home/andy/.nix-profile/bin:/usr/local/bin:/usr/bin:/bin"'
want 'User=andy'
want 'Group=andy'
want 'Restart=on-failure'
want 'RestartSec=5s'
want 'Wants=network-online.target'
want 'NoNewPrivileges=true'
want 'X-RestartIfChanged=false'
grep -qE '^After=.*network-online\.target' "$unit" || { echo "FAIL: not After=network-online.target"; fail=1; }
# A second unit with its own name would race the running one for the port.
[ "$(jq -r 'keys[] | select(test("fanin"; "i") and (startswith("oc-pr-") | not))' "$1/services/services.json")" = fanind.service ] \
  || { echo "FAIL: more than one fanind unit"; fail=1; }

[ "$fail" = 0 ] && echo "ok: $unit"
exit "$fail"
