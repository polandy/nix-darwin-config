#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/task.sh — runs task-start and the plugin task-env with real git and node, and a fake bun.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

setup() { # a project whose main checkout is one commit ahead of origin/main
  T=$(mktemp -d "$S/case.XXXXXX")
  mkdir -p "$T/bin" "$T/s" "$T/wt" "$T/home"
  repo=$T/s/one
  git init -q -b agent/one "$repo"
  git -C "$repo" config user.name t
  git -C "$repo" config user.email t@example.com
  touch "$repo/bun.lock"
  git -C "$repo" add bun.lock
  git -C "$repo" commit -q -m base
  main=$(git -C "$repo" rev-parse HEAD)
  git -C "$repo" update-ref refs/remotes/origin/main "$main"
  git -C "$repo" commit -q --allow-empty -m ahead
  cat >"$T/bin/bun" <<'FAKE'
#!/usr/bin/env bash
F=${0%/bin/*}
echo "bun $* proxy=$HTTPS_PROXY in=$PWD" >>"$F/calls"
[ ! -e "$F/broken" ] || { echo "no such package" >&2; exit 1; }
FAKE
  chmod +x "$T/bin/bun"
  : >"$T/calls"
}
add() { git -C "$repo" worktree add -q --detach "$T/wt/$1"; }
start() { # start <slug>: as OpenCode does it, in a detached worktree that it removes on failure
  add "$1"
  setup_only "$1"
  [ "$rc" = 0 ] || git -C "$repo" worktree remove --force "$T/wt/$1"
}
setup_only() {
  rc=0
  (cd "$T/wt/$1" && env PATH="$T/bin:$PATH" OPENCODE_WORKTREE_PATH="$T/wt/$1" OPENCODE_WORKTREE_BASE="$repo" FIRST_PORT=47120 SLOTS=4 PROXY_PORT=47100 \
    bash -euo pipefail "$here/../task-start.sh") >"$T/out" 2>&1 || rc=$?
}
check() { # check <name> <command>...
  cases=$((cases + 1))
  "${@:2}" || { echo "FAIL $1, output:"; sed 's/^/    /' "$T/out"; fails=$((fails + 1)); }
}
expect() { check "$1: exit code $rc" [ "$rc" = "$2" ]; check "$1: says '$3'" grep -q -- "$3" "$T/out"; }
port() { sed -n 's/^E2E_PORT=//p' "$T/wt/.env-$1"; }
branches() { git -C "$repo" for-each-ref --format='%(refname:short)' refs/heads | tr '\n' ' '; }

setup; start kind-panda
check "start" [ "$rc" = 0 ]
check "branch of the slug" [ "$(git -C "$T/wt/kind-panda" symbolic-ref --short HEAD)" = agent/kind-panda ]
check "from origin/main, not from the main checkout" [ "$(git -C "$T/wt/kind-panda" rev-parse HEAD)" = "$main" ]
check "no upstream" [ -z "$(git -C "$repo" config --get-regexp '^branch\.')" ]
check "ports" [ "$(tr '\n' ' ' <"$T/wt/.env-kind-panda")" = "E2E_PORT=47120 E2E_FEED_PORT=47121 E2E_OIDC_PORT=47122 E2E_CHRISTMAS_PORT=47123 PORT=47124 " ]
check "packages through the proxy" grep -qx "bun install --frozen-lockfile --ignore-scripts proxy=http://127.0.0.1:47100 in=$T/wt/kind-panda" "$T/calls"
check "worktree is clean" [ -z "$(git -C "$T/wt/kind-panda" status --porcelain)" ]

setup_only kind-panda; expect "a second start in the same worktree" 128 "already exists"
check "it keeps the ports and the branch" [ "$(port kind-panda) $(git -C "$T/wt/kind-panda" symbolic-ref --short HEAD)" = "47120 agent/kind-panda" ]

start two; start three; start four
check "a slot each" [ "$(port two) $(port three) $(port four)" = "47130 47140 47150" ]
start five; expect "all slots taken" 1 "4 tasks are open, remove one first"
check "all slots taken: nothing left" [ "$(branches)$(find "$T/wt" -maxdepth 1 -name "*five*")" = "agent/four agent/kind-panda agent/one agent/three agent/two " ]
git -C "$repo" worktree remove "$T/wt/three"; start six
check "slot of a removed worktree is free" [ "$rc $(port six)" = "0 47140" ]
check "its file is gone" [ ! -e "$T/wt/.env-three" ]
check "its branch stays" git -C "$repo" show-ref -q --verify refs/heads/agent/three

setup; for slug in a b c d; do add "$slug"; done
for slug in a b c d; do (setup_only "$slug"; exit "$rc") & done; wait
check "started at once: a slot each" [ "$(cat "$T"/wt/.env-? | grep -c '^E2E_PORT=') $(cat "$T"/wt/.env-? | sort -u | grep -c '^E2E_PORT=')" = "4 4" ]

setup; touch "$T/broken"; start red; expect "install fails" 1 "no such package"
check "install fails: no branch, no file" [ "$(branches)$(find "$T/wt" -maxdepth 1 -name "*red*")" = "agent/one " ]
rm "$T/broken"; start red
check "the same name works afterwards" [ "$rc $(port red)" = "0 47120" ]

setup; git -C "$repo" branch agent/kept; kept=$(git -C "$repo" rev-parse agent/kept); start kept
expect "branch exists" 128 "agent/kept' already exists"
check "that branch is kept" [ "$(git -C "$repo" rev-parse agent/kept)" = "$kept" ]
start one; expect "slug is the project's name" 128 "agent/one' already exists"
check "no file left" [ ! -e "$T/wt/.env-one" ]

setup; git -C "$repo" update-ref -d refs/remotes/origin/main; start early; expect "no origin/main" 1 "agent-run refresh"
setup; git -C "$repo" rm -q bun.lock; git -C "$repo" commit -q -m php; git -C "$repo" update-ref refs/remotes/origin/main HEAD; start php
check "no lock file: nothing to install" [ "$rc$(cat "$T/calls")" = 0 ]
rc=0; (cd "$repo" && env -u OPENCODE_WORKTREE_PATH bash -euo pipefail "$here/../task-start.sh") >"$T/out" 2>&1 || rc=$?
expect "by hand in the main checkout" 1 "only OpenCode"
check "main checkout is as before" [ "$(git -C "$repo" symbolic-ref --short HEAD)" = agent/one ]

cat >"$S/plugin.mjs" <<'JS'
const [file, location, cwd] = process.argv.slice(2)
let hook
await (await import(file)).default.setup({ location: { directory: location }, shell: { hook: async (name, f) => { if (name === "create.before") hook = f } } })
const event = { cwd, env: { KEPT: "1" } }
await hook(event)
console.log(Object.entries(event.env).map((e) => e.join("=")).join(" "))
JS
cp "$here/../task-env.js" "$S/task-env.mjs"
plugin() { HOME=$T/home node "$S/plugin.mjs" "$S/task-env.mjs" "$@" 2>&1; }
setup; start tidy-owl; mkdir "$T/wt/tidy-owl/src"
all="KEPT=1 E2E_PORT=47120 E2E_FEED_PORT=47121 E2E_OIDC_PORT=47122 E2E_CHRISTMAS_PORT=47123 PORT=47124"
check "plugin: in the worktree" [ "$(plugin "$T/wt/tidy-owl" "$T/wt/tidy-owl")" = "$all" ]
check "plugin: in a folder of it" [ "$(plugin "$T/wt/tidy-owl/src" "$T/wt/tidy-owl/src")" = "$all" ]
check "plugin: the session's worktree, command elsewhere" [ "$(plugin "$T/wt/tidy-owl" /tmp)" = "$all" ]
check "plugin: main checkout" [ "$(plugin "$repo" "$repo")" = KEPT=1 ]
check "plugin: worktree without ports" [ "$(plugin "$T/wt/none" "$T/wt/none")" = KEPT=1 ]
printf 'PORT=47124\nPATH=/evil\nE2E_PORT=1 x\n' >"$T/wt/.env-tidy-owl"
check "plugin: only ports" [ "$(plugin "$T/wt/tidy-owl" "$T/wt/tidy-owl")" = "KEPT=1 PORT=47124" ]

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
