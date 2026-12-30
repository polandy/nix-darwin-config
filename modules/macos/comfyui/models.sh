# `comfyui-models`: fetches the models of my.comfyui.models that are missing (docs/user/comfyui.md). Never replaces or deletes a finished file.

if [ "$(id -un)" != "$RUN_AS" ]; then
  # The service account cannot enter the caller's home.
  cd /
  exec "$SUDO" -H -u "$RUN_AS" "$0"
fi

failed=0
fail() {
  echo "FAIL  $1: $2" >&2
  failed=1
}
matches() { sha256sum -c --status <<<"$2  $1"; }

while read -r hash folder url; do
  name=$folder/${url##*/}
  file=$MODELS_DIR/$name
  # With the hash, so that a changed pin never resumes another file's bytes.
  part=$file.${hash:0:12}.part
  if [ -e "$file" ]; then
    if matches "$file" "$hash"; then
      echo "ok    $name"
    else
      fail "$name" "exists with another hash, left as it is; move it away to fetch the pinned file"
    fi
    continue
  fi
  echo "fetch $name"
  mkdir -p "${file%/*}"
  if ! curl -fL --retry 5 -C - -o "$part" "$url"; then
    fail "$name" "download incomplete; run comfyui-models again to go on"
  elif ! matches "$part" "$hash"; then
    rm -f "$part"
    fail "$name" "wrong hash, download discarded"
  else
    mv "$part" "$file"
    echo "ok    $name"
  fi
done <"$MODELS_FILE"
exit "$failed"
