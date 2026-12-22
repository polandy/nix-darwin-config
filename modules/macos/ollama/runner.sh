# Shared by check.sh and memory-watch.sh (default.nix puts it in front of both): the MLX runner of a model and its memory.

# "<pid> <port>" of every `ollama runner --model <model>` whose parent is `ollama serve`; nothing when there is none.
find_runner() {
  "$PS" -axww -o pid= -o ppid= -o command= | awk -v model="$1" '
    { n = split($3, path, "/") }
    path[n] != "ollama" { next }
    $4 == "serve" { server[$1] = 1 }
    $4 == "runner" && $5 == "--model" && ($6 == model || $6 == model ":latest") {
      parent[$1] = $2
      for (i = 7; i < NF; i++) if ($i == "--port") port[$1] = $(i + 1)
    }
    END { for (pid in parent) if (parent[pid] in server) print pid, port[pid] }'
}

# Physical footprint in MiB. RSS leaves out the GPU memory. Only a plain byte count is accepted, never a rounded "17 GB".
footprint_mb() {
  local bytes
  bytes=$({ "$FOOTPRINT" -f bytes -p "$1" 2>/dev/null || true; } |
    sed -nE 's/^[[:space:]]*phys_footprint:[[:space:]]*([0-9]+)( B)?[[:space:]]*$/\1/p')
  [[ $bytes =~ ^[1-9][0-9]*$ ]] || return 1
  echo $((bytes / 1048576))
}
