#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/task.sh — runs task-start, task-new, task-remove and the plugin task-env with real git and node, and a fake bun.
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
[ ! -e "$F/stopped" ] || { kill -TERM 0; sleep 60; }
FAKE
  { echo '#!/usr/bin/env -S bash -euo pipefail'; cat "$here/../task-start.sh"; } >"$T/bin/task-start"
  for name in new remove; do
    { echo '#!/usr/bin/env -S bash -euo pipefail'; cat "$here/../task-checkout.sh" "$here/../task-$name.sh"; } >"$T/bin/task-$name"
  done
  chmod +x "$T"/bin/*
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
in_box() { # in_box <folder> <command>...: as the agent's shell does it, in a process group of its own
  rc=0
  (cd "$1" && exec env HOME="$T/home" PATH="$T/bin:$PATH" FIRST_PORT=47120 SLOTS=4 PROXY_PORT=47100 setsid --wait "${@:2}") >"$T/out" 2>&1 || rc=$?
}
left() { echo "$(branches)$(find "$T/wt" -mindepth 1 -maxdepth 1 ! -name .lock -printf '%f ')$(git -C "$repo" worktree list | wc -l)"; }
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

setup; in_box "$repo" task-new fix-login
check "task-new" [ "$rc" = 0 ]
check "task-new: says the folder and the branch" grep -q "^$T/wt/fix-login .*agent/fix-login" "$T/out"
check "task-new: branch from origin/main" [ "$(git -C "$T/wt/fix-login" symbolic-ref --short HEAD) $(git -C "$T/wt/fix-login" rev-parse HEAD)" = "agent/fix-login $main" ]
check "task-new: ports and packages" [ "$(port fix-login) $(grep -c "in=$T/wt/fix-login\$" "$T/calls")" = "47120 1" ]
check "task-new: main checkout is as before" [ "$(git -C "$repo" symbolic-ref --short HEAD)$(git -C "$repo" status --porcelain)" = agent/one ]
before=$(left)
in_box "$repo" task-new fix-login; expect "task-new: name of an open task" 1 "'fix-login' is taken"
in_box "$repo" task-new one; expect "task-new: name of the project" 1 "'one' is taken"
for name in "" -x A a/b ..; do in_box "$repo" task-new "$name"; expect "task-new: name '$name'" 1 "a-z, 0-9"; done
in_box "$repo" task-new; expect "task-new: no name" 1 "usage: task-new"
in_box "$T/wt/fix-login" task-new two; expect "task-new: in a worktree" 1 "main checkout"
in_box "$T/home" task-new two; expect "task-new: outside a repository" 1 "main checkout"
git clone -q "$repo" "$T/home/two"; in_box "$T/home/two" task-new two; expect "task-new: another repository" 1 "main checkout"
check "task-new: refusals leave nothing" [ "$(left)" = "$before" ]
start by-app; in_box "$repo" task-new three; in_box "$repo" task-new four
check "a slot each, whoever made it" [ "$(port by-app) $(port three) $(port four)" = "47130 47140 47150" ]
before=$(left); in_box "$repo" task-new five; expect "task-new: all slots taken" 1 "4 tasks are open, remove one first"
check "task-new: all slots taken: nothing left" [ "$(left)" = "$before" ]

touch "$T/wt/three/new"; in_box "$repo" task-remove three; expect "task-remove: untracked file" 128 "modified or untracked"
echo x >"$T/wt/four/bun.lock"; in_box "$repo" task-remove four; expect "task-remove: changed file" 128 "modified or untracked"
check "task-remove: refusals change nothing" [ "$(left) $(port three) $(port four)" = "$before 47140 47150" ]
in_box "$repo" task-remove three --force; check "task-remove --force" [ "$rc" = 0 ]
in_box "$repo" task-remove by-app; check "task-remove: one that the app made" [ "$rc" = 0 ]
check "task-remove: folder and ports are gone" [ -z "$(find "$T/wt" -name '*three' -o -name '*by-app')" ]
check "task-remove: the branch stays" git -C "$repo" show-ref -q --verify refs/heads/agent/three
in_box "$repo" task-new three; expect "task-new: name of a kept branch" 1 "'three' is taken"
in_box "$repo" task-new five; check "task-remove: its slot is free" [ "$rc $(port five)" = "0 47130" ]
rm "$T/wt/five/.git"; in_box "$repo" task-remove five; expect "task-remove: half removed" 128 "does not exist"
in_box "$repo" task-remove --force five; check "task-remove --force: half removed" [ "$rc$(find "$T/wt" -name '*five')" = 0 ]
git -C "$repo" branch -q -D agent/five; in_box "$repo" task-new five
in_box "$repo" task-remove none; expect "task-remove: no such task" 1 "no task 'none'"
in_box "$repo" task-remove ../s/one --force; expect "task-remove: a path" 1 "a-z, 0-9"
in_box "$T/wt/five" task-remove five; expect "task-remove: in the worktree" 1 "main checkout"
git clone -q "$repo" "$T/s/two"; in_box "$T/s/two" task-remove five --force; expect "task-remove: another project's task" 1 "no task 'five'"
check "it is still there" [ -d "$T/wt/five" ]

setup; before=$(left); touch "$T/broken"; in_box "$repo" task-new red; expect "task-new: install fails" 1 "no such package"
check "task-new: install fails: nothing left" [ "$(left)" = "$before" ]
rm "$T/broken"; touch "$T/stopped"; in_box "$repo" task-new red
check "task-new: stopped during the install: exit code $rc" [ "$rc" != 0 ]
check "task-new: stopped: nothing left" [ "$(left)" = "$before" ]
rm "$T/stopped"; in_box "$repo" task-new red; check "task-new: the same name works afterwards" [ "$rc $(port red)" = "0 47120" ]
git -C "$repo" update-ref -d refs/remotes/origin/main; before=$(left); in_box "$repo" task-new early; expect "task-new: no origin/main" 1 "agent-run refresh"
check "task-new: no origin/main: nothing left" [ "$(left)" = "$before" ]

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
check "plugin: session in the main checkout, command in the worktree" [ "$(plugin "$repo" "$T/wt/tidy-owl")" = "$all" ]
check "plugin: the same with a relative folder" [ "$(plugin "$repo" ../../wt/tidy-owl)" = "$all" ]
check "plugin: main checkout" [ "$(plugin "$repo" "$repo")" = KEPT=1 ]
check "plugin: worktree without ports" [ "$(plugin "$T/wt/none" "$T/wt/none")" = KEPT=1 ]
printf 'PORT=47124\nPATH=/evil\nE2E_PORT=1 x\n' >"$T/wt/.env-tidy-owl"
check "plugin: only ports" [ "$(plugin "$T/wt/tidy-owl" "$T/wt/tidy-owl")" = "KEPT=1 PORT=47124" ]

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
