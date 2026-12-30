# Loads a pf anchor and switches pf on, for the loaders here and in ../agent-account. Put before a script by its Nix module.

# Never fails: with errexit a full disk would end the loader before it acts.
log() { echo "$(date) $*" >&2 || true; }

# pf refuses a load as busy when another begins meanwhile. The last to begin always gets through, so there may be as many loaders as tries.
tries=5
pause() { sleep 1; }

load_anchor() { # load_anchor <rules>; one try, sets load_error when it fails
  local out
  load_error=""
  if ! out=$(printf '%s' "$1" | "$PFCTL" -a "$ANCHOR" -f - 2>&1); then
    load_error="pfctl failed to load $ANCHOR: $out"
    return 1
  fi
  if ! "$PFCTL" -s info 2>/dev/null | grep -q '^Status: Enabled'; then
    "$PFCTL" -E >/dev/null 2>&1 || {
      load_error="pfctl -E failed"
      return 1
    }
  fi
}
