#!/usr/bin/env bash
# Usage: modules/macos/comfyui/tests/output-prune.sh — runs output-prune.sh on a scratch directory.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

prune() { env -i PATH="$PATH" OUTPUT_DIR="$1" MAX_AGE_DAYS=30 bash -euo pipefail "$here/../output-prune.sh"; }
check() { # check <name> <command...>
  cases=$((cases + 1))
  "${@:2}" || { echo "FAIL $1"; fails=$((fails + 1)); }
}
gone() { [ ! -e "$1" ]; }
kept() { [ -e "$1" ]; }

mkdir -p "$T/output/sub" "$T/models" "$T/input"
old() { touch -d '31 days ago' "$1"; }
old "$T/output/old.png"; old "$T/output/sub/old image.png"; old "$T/models/old.safetensors"; old "$T/input/old.png"
touch -d '29 days ago' "$T/output/young.png"
ln -s "$T/models" "$T/output/link"

check "runs" prune "$T/output"
check "old image removed" gone "$T/output/old.png"
check "old image in a subfolder removed" gone "$T/output/sub/old image.png"
check "young image kept" kept "$T/output/young.png"
check "model kept, also behind a link" kept "$T/models/old.safetensors"
check "input kept" kept "$T/input/old.png"

old "$T/models/old.safetensors"
ln -s "$T/models" "$T/linked-output"
check "an output folder that is a link: runs" prune "$T/linked-output"
check "an output folder that is a link: not followed" kept "$T/models/old.safetensors"
check "no output folder yet" prune "$T/missing"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
