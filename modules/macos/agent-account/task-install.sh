# `task-install`: the packages of the lock file in the current folder, through the proxy; agent-run install and task-start run it too (docs/dev/agent-tasks.md).
die() { echo "task-install: $1" >&2; exit 70; }

[ $# = 0 ] || die "it takes nothing, run it in the folder of the lock file"
export HTTPS_PROXY="http://127.0.0.1:$PROXY_PORT"
if [ -f bun.lock ] || [ -f bun.lockb ]; then
  [ ! -f package-lock.json ] || echo "task-install: two lock files, bun's counts and package-lock.json does not"
  exec bun install --frozen-lockfile --ignore-scripts
elif [ -f package-lock.json ]; then
  exec npm ci --ignore-scripts --no-audit --no-fund
elif [ -f vendor/modules.txt ]; then
  echo "task-install: the Go modules are in vendor, nothing to load"
elif [ -f go.mod ]; then
  die "Go modules outside of vendor cannot be loaded in the sandbox; for a lock file in another folder, run task-install there"
else
  die "no lock file in $PWD, run task-install in the folder that has one"
fi
