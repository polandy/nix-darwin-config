# Deletes the images in $OUTPUT_DIR older than $MAX_AGE_DAYS; links are not followed.

[ -d "$OUTPUT_DIR" ] || exit 0
find -P "$OUTPUT_DIR" -type f -mmin "+$((MAX_AGE_DAYS * 24 * 60))" -delete
