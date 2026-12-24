#!/usr/bin/env bash
# Usage: modules/home-manager/generic/claude-code/tests/read-denials.sh <activation script> <settings.json path in it> <denials as JSON>
# Runs the built activation steps that write ~/.claude/settings.json against a scratch file: a host's own settings must survive.
# shellcheck disable=SC2016 # jq's variables
set -euo pipefail
script=$1 real=$2 denials=$3
T=$(mktemp -d)
trap 'rm -r "$T"' EXIT
fails=0
settings=$T/settings.json

# Never the real file.
sed "s|$real|$settings|g" "$script" >"$T/activate"
if grep -qF "$real" "$T/activate" || ! grep -qF "$settings" "$T/activate"; then
  echo "FAIL $real not redirected to the scratch file"
  exit 1
fi

activate() { bash -euo pipefail -c 'errorEcho() { echo "$*" >&2; }; run() { "$@"; }; . "$1"' _ "$T/activate"; }

check() { # check <name> <jq condition>, with $denials and $own
  if ! jq -e --argjson denials "$denials" --slurpfile own "$T/own.json" "\$own[0] as \$own | $2" "$settings" >/dev/null; then
    echo "FAIL $1"
    jq . "$settings" | sed 's/^/    /'
    fails=$((fails + 1))
  fi
}

# As on a dev machine: hooks, model and autoMode by hand, and a deny list of its own that shares one rule.
cat >"$T/own.json" <<'EOF'
{
  "model": "opus",
  "autoMode": {"environment": ["mine"]},
  "hooks": {"Stop": [{"hooks": [{"type": "command", "command": "mine"}]}]},
  "permissions": {"allow": ["Bash(mine:*)"], "ask": ["Bash(asked:*)"], "deny": ["Bash(never:*)", "Read(~/.ssh/**)"], "defaultMode": "plan"}
}
EOF
cp "$T/own.json" "$settings"
activate
check "every denial is there" '$denials - .permissions.deny == []'
check "a denial is there once" '.permissions.deny | length == (unique | length)'
check "model, autoMode and hooks stay" '[.model, .autoMode, .hooks] == [$own.model, $own.autoMode, $own.hooks]'
check "allow, ask and defaultMode stay" '(.permissions | del(.deny)) == ($own.permissions | del(.deny))'
check "own denials stay, first" '.permissions.deny[:2] == $own.permissions.deny'

cp "$settings" "$T/first.json"
activate
cmp -s "$settings" "$T/first.json" || { echo "FAIL a second switch changes the file"; fails=$((fails + 1)); }

echo '{"model":"opus"}' >"$settings"
activate
check "settings without permissions get the denials and no allow" '$denials - .permissions.deny == [] and (.permissions | has("allow") | not) and .model == "opus"'

rm "$settings"
activate
check "a missing file is created" '$denials - .permissions.deny == []'

echo '{"model":' >"$settings"
if activate 2>/dev/null; then echo "FAIL a broken file is overwritten"; fails=$((fails + 1)); fi
[ "$(cat "$settings")" = '{"model":' ] || { echo "FAIL a broken file is changed"; fails=$((fails + 1)); }

echo "$fails failed"
[ "$fails" = 0 ]
