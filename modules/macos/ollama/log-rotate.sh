# `ollama-log-rotate <file>...`: copy + truncate each file once it exceeds $MAX_BYTES, keeping $KEEP gzipped copies.

rotate() {
  local log=$1 size i
  [ -f "$log" ] || return 0
  size=$(stat -c %s "$log")
  [ "$size" -gt "$MAX_BYTES" ] || return 0

  rm -f "$log.$KEEP.gz"
  for ((i = KEEP - 1; i >= 1; i--)); do
    if [ -f "$log.$i.gz" ]; then
      mv "$log.$i.gz" "$log.$((i + 1)).gz"
    fi
  done

  cp "$log" "$log.1"
  # The writer holds the file with O_APPEND, so it continues at offset 0.
  : >"$log"
  gzip -f "$log.1"
}

for file in "$@"; do
  rotate "$file"
done
