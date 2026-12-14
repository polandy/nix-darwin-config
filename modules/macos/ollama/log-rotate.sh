# `ollama-log-rotate`: copy + truncate $LOG_FILE once it exceeds $MAX_BYTES, keeping $KEEP gzipped copies.

[ -f "$LOG_FILE" ] || exit 0
size=$(stat -c %s "$LOG_FILE")
[ "$size" -gt "$MAX_BYTES" ] || exit 0

rm -f "$LOG_FILE.$KEEP.gz"
for ((i = KEEP - 1; i >= 1; i--)); do
  if [ -f "$LOG_FILE.$i.gz" ]; then
    mv "$LOG_FILE.$i.gz" "$LOG_FILE.$((i + 1)).gz"
  fi
done

cp "$LOG_FILE" "$LOG_FILE.1"
# The writer holds the file with O_APPEND, so it continues at offset 0.
: >"$LOG_FILE"
gzip -f "$LOG_FILE.1"
