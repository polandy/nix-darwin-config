# Loads a pf anchor and switches pf on, for the loaders here and in ../agent-account. Put before a script by its Nix module.

# Never fails: with errexit a full disk would end the loader before it acts.
log() { echo "$(date) $*" >&2 || true; }

load_anchor() { # load_anchor <rules>
  local out
  if ! out=$(printf '%s' "$1" | "$PFCTL" -a "$ANCHOR" -f - 2>&1); then
    log "pfctl failed to load $ANCHOR: $out"
    return 1
  fi
  if ! "$PFCTL" -s info 2>/dev/null | grep -q '^Status: Enabled'; then
    "$PFCTL" -E >/dev/null 2>&1 || {
      log "pfctl -E failed"
      return 1
    }
  fi
}
