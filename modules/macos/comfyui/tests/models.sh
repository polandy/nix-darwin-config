#!/usr/bin/env bash
# Usage: modules/macos/comfyui/tests/models.sh — runs models.sh against a fake curl and sudo.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }

setup() {
  T=$(mktemp -d)
  mkdir "$T/bin" "$T/served"
  # Appends what is missing, like -C -; "cut" holds the number of bytes after which the connection breaks, once.
  cat >"$T/bin/curl" <<'FAKE'
#!/usr/bin/env bash
out="" url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -o) out=$2; shift 2 ;;
    -C) [ "$2" = - ] || exit 64; shift 2 ;;
    http*) url=$1; shift ;;
    *) shift ;;
  esac
done
echo "$url" >>"$F/curl.log"
file=$F/served/${url##*/}
[ -e "$file" ] || exit 22
have=0
[ ! -e "$out" ] || have=$(wc -c <"$out")
if [ -e "$F/cut" ]; then
  tail -c "+$((have + 1))" "$file" | head -c "$(cat "$F/cut")" >>"$out"
  rm "$F/cut"
  exit 18
fi
tail -c "+$((have + 1))" "$file" >>"$out"
FAKE
  printf '#!/usr/bin/env bash\necho "$*"\n' >"$T/bin/sudo"
  chmod +x "$T/bin/"*
  printf 'model a' >"$T/served/a.safetensors"
  printf 'model b' >"$T/served/b.safetensors"
  {
    echo "$(sha 'model a') vae https://example.org/a.safetensors"
    echo "$(sha 'model b') loras https://example.org/b.safetensors"
  } >"$T/list"
  a=$T/models/vae/a.safetensors b=$T/models/loras/b.safetensors
}

run() {
  rc=0
  env -i PATH="$T/bin:$PATH" F="$T" MODELS_FILE="$T/list" MODELS_DIR="$T/models" RUN_AS="${RUN_AS-$(id -un)}" SUDO="$T/bin/sudo" \
    bash -euo pipefail "$here/../models.sh" >"$T/out" 2>&1 || rc=$?
}

expect() { # expect <name> <rc> <pattern in the output>
  cases=$((cases + 1))
  if [ "$rc" != "$2" ] || ! grep -q -- "$3" "$T/out"; then
    echo "FAIL $1: rc=$rc (want $2), output:"
    sed 's/^/    /' "$T/out"
    fails=$((fails + 1))
  fi
}
check() { # check <name> <command...>
  cases=$((cases + 1))
  "${@:2}" || { echo "FAIL $1"; fails=$((fails + 1)); }
}
holds() { [ "$(cat "$1" 2>/dev/null)" = "$2" ]; }
absent() { [ ! -e "$1" ]; }
files() { [ "$(find "$T/models" -type f | wc -l)" -eq "$1" ]; }
requests() { [ "$( (cat "$T/curl.log" 2>/dev/null || true) | wc -l)" -eq "$1" ]; }

setup; run
expect "fresh: both fetched" 0 "ok.*loras/b.safetensors"
check "fresh: a in place" holds "$a" "model a"
check "fresh: b in place" holds "$b" "model b"
check "fresh: nothing else left" files 2
run
expect "second run" 0 "ok.*vae/a.safetensors"
check "second run: no request" requests 2
rm -rf "$T"

setup; echo 3 >"$T/cut"; run
expect "broken download: reported" 1 "vae/a.safetensors.*run comfyui-models again"
check "broken download: no final name" absent "$a"
check "broken download: the next model is fetched" holds "$b" "model b"
printf 'XXXXXXX' >"$T/served/a.safetensors"; run
expect "resumed from the kept bytes, so the other content shows as a wrong hash" 1 "wrong hash"
rm -rf "$T"

setup; echo 3 >"$T/cut"; run; run
expect "broken download: resumed" 0 "ok.*vae/a.safetensors"
check "resumed: content" holds "$a" "model a"
check "resumed: no partial file left" files 2
rm -rf "$T"

setup; printf 'tampered' >"$T/served/a.safetensors"; run
expect "wrong hash: reported" 1 "vae/a.safetensors.*wrong hash"
check "wrong hash: no final name, partial file gone" files 1
check "wrong hash: the next model is fetched" holds "$b" "model b"
rm -rf "$T"

setup; mkdir -p "$T/models/vae"; echo mine >"$a"; echo other >"$T/models/vae/other.safetensors"; run
expect "existing file with another hash: reported" 1 "vae/a.safetensors.*another hash"
check "existing file: untouched" holds "$a" mine
check "other file: untouched" holds "$T/models/vae/other.safetensors" other
check "existing file: not requested" requests 1
rm -rf "$T"

setup; rm "$T/served/a.safetensors"; run
expect "not served: reported" 1 "vae/a.safetensors.*download"
check "not served: the next model is fetched" holds "$b" "model b"
rm -rf "$T"

setup; RUN_AS=someone-else run
expect "wrong account: handed to sudo" 0 "-u someone-else .*models.sh"
check "wrong account: nothing fetched before" requests 0
rm -rf "$T"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
