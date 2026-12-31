#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/run.sh — runs agent-run (run.sh) and its probes (probes.sh) with real git against a fake sandbox and fake tools.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
fails=0 cases=0
S=$(mktemp -d)
trap 'rm -rf "$S"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

git init -q "$S/repo"
git -C "$S/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
base=$(git -C "$S/repo" rev-parse HEAD)
git -C "$S/repo" bundle create -q "$S/in.bundle" --all
echo "do it" >"$S/prompt"

# Runs a command with a socket as stdin, as sshd does: there bash -c reads ~/.bashrc.
cat >"$S/with-socket.py" <<'PY'
import socket, subprocess, sys
ours, theirs = socket.socketpair()
sys.exit(subprocess.run(sys.argv[1:], stdin=theirs).returncode)
PY

setup() { # a sandbox that holds, and the task `t`
  T=$(mktemp -d "$S/case.XXXXXX")
  mkdir "$T/bin"
  cat >"$T/sandbox-exec" <<'FAKE'
#!/usr/bin/env bash
echo "sandbox-exec ${*:1:10}" >>"${0%/*}/calls"
while [ "$1" != -f ]; do shift; done
shift 2
exec "$@"
FAKE
  # calls: "<tool> <arguments>"; $F/broken holds "<tool> <pattern> <exit code> <message>" lines that override the answer.
  cat >"$T/bin/tool" <<'FAKE'
#!/usr/bin/env bash
tool=${0##*/} F=${0%/bin/*}
echo "$tool $*" >>"$F/calls"
env >"$F/env-$tool"
while read -r t pattern rc message; do
  [[ $t == "$tool" && "$*" == *$pattern* ]] && { echo "$message" >&2; exit "$rc"; }
done <"$F/broken"
[ "$tool" != mv ] || [ ! -e "$F/moves" ] || exec /bin/mv "$@"
case "$tool $*" in
  # Above 128 for a stdin that is open and silent, 1 at its end.
  opencode*) read -r -t 0.1 _; echo $? >"$F/stdin" ;;
  "nc "*" 47110") echo "Connection refused" >&2; exit 1 ;;
  "nc "*" 47100" | bun* | npm* | "go version" | "node --version" | zsh* | rg* | jq* | curl* | "vibe --version") exit 0 ;;
  vibe*) cat >"$F/prompt" ;;
  "mv "*"/vibe-home "* | "mv "*"/base-commits "*) echo "mv: Operation not permitted" >&2; exit 1 ;;
  mv*) exec /bin/mv "$@" ;;
  "node -e"*) echo "listen EPERM: Operation not permitted" >&2; exit 1 ;;
  "security list-keychains") echo "security: SecKeychainCopySearchList: One or more parameters passed to a function were not valid." >&2; exit 1 ;;
  "ln "*" "*/opencode-worktrees) exec /bin/ln "$@" ;;
  nc* | ls* | touch* | ln* | nix* | osascript* | crontab* | sudo*) echo "$tool: Operation not permitted" >&2; exit 1 ;;
  *) exit 1 ;;
esac
FAKE
  chmod +x "$T/sandbox-exec" "$T/bin/tool"
  cp "$T/bin/tool" "$T/bin/nix"
  for tool in npm go nc ls touch ln mv zsh task-new bun node rg jq curl vibe opencode security osascript open screencapture pbpaste launchctl crontab sudo; do ln -s tool "$T/bin/$tool"; done
  { printf '#!/usr/bin/env -S bash -euo pipefail\nPROXY_PORT=47100\n'; cat "$here/../task-install.sh"; } >"$T/bin/task-install"
  chmod +x "$T/bin/task-install"
  : >"$T/broken"
  echo "if shopt -q login_shell; then PATH=$T/bin:\$PATH; fi" >"$T/login-env"
  run new t "$S/in.bundle" "$base"
  : >"$T/calls"
}

run() {
  rc=0
  env AGENT="${WHO-$(id -un)}" AGENT_HOME=/Users/agent PRIMARY_HOME=/Users/andy OPENCODE_DIR="$T/opencode" EXPERIMENTS_DIR="$T/experiments" PROJECTS=projects WORKTREES=worktrees \
    SERVER_HOME=opencode-home CODE=code TASK_HOME=home SCRATCH=tmp RESULTS=results VIBE=vibe-home BASE_COMMITS=base-commits WORKTREE_LINK=.git/opencode-worktrees OPEN_TASKS="$T/open-tasks" SANDBOX_EXEC="$T/sandbox-exec" PROFILE=/profile.sb \
    PROBES="$here/../probes.sh" CONFIG=/nix/store/vibe.toml BOX_PATH="$T/bin:$PATH" BROWSERS="${BROWSERS-}" PROXY_PORT=47100 ZSH="$T/bin/zsh" LOGIN_ENV="$T/login-env" \
    OPENCODE_CONFIG="${OPENCODE_CONFIG-/nix/store/opencode}" OPENCODE_PORT=47110 LOADED_FILE="$T/loaded" PASSWORD_FILE="$T/password" \
    MODEL_URL=http://127.0.0.1:47101/v1 DEFAULT_MODEL=qwen NIX="$T/bin/nix" SECRET=leak HTTPS_PROXY=http://leak \
    ${VIA:+python3 "$VIA"} bash -euo pipefail "$here/../run.sh" "$@" >"$T/out" 2>&1 || rc=$?
}

expect() { # expect <name> <rc> <pattern in the output or calls>... ; !<pattern> must be missing
  cases=$((cases + 1))
  local name=$1 want=$2 bad="" pattern
  shift 2
  [ "$rc" = "$want" ] || bad="rc=$rc (want $want)"
  for pattern in "$@"; do
    if [[ $pattern == !* ]]; then
      ! grep -q -- "${pattern#!}" "$T/out" "$T/calls" || bad="$bad; has '${pattern#!}'"
    else
      grep -q -- "$pattern" "$T/out" "$T/calls" || bad="$bad; no '$pattern'"
    fi
  done
  [ -z "$bad" ] || { echo "FAIL $name: $bad, output:"; sed 's/^/    /' "$T/out"; fails=$((fails + 1)); }
}
check() { # check <name> <command>...
  cases=$((cases + 1))
  "${@:2}" || { echo "FAIL $1"; fails=$((fails + 1)); }
}

setup
expect "new" 0 "$T/experiments/t"
check "clone on its branch" [ "$(git -C "$T/experiments/t/code" symbolic-ref --short HEAD)" = agent/t ]
check "clone at the commit" [ "$(git -C "$T/experiments/t/code" rev-parse HEAD)" = "$base" ]
check "clone without a remote" [ -z "$(git -C "$T/experiments/t/code" remote)" ]
check "origin/main is the commit" [ "$(git -C "$T/experiments/t/code" rev-parse refs/remotes/origin/main)" = "$base" ]
run new t "$S/in.bundle" "$base"; expect "existing task" 70 "exists already"
check "existing task is kept" [ -s "$T/experiments/t/base-commits/t.commit" ]
for name in Bad ../x a/b a.b ""; do run new "$name" "$S/in.bundle" "$base"; expect "bad name '$name'" 70 "is not \[a-z0-9-\]+"; done
run new u "$S/in.bundle" "${base//[0-9]/a}"; expect "commit not in the bundle" 70 "no clone of"
check "a failed task leaves nothing" [ ! -e "$T/experiments/u" ]
run new u "$S/in.bundle" --all; expect "not a commit" 70 "not a full commit hash"
run new u "$S/none" "$base"; expect "no bundle" 70 "no readable bundle"
cp "$S/in.bundle" "$T/closed"; chmod 0 "$T/closed"; run new u "$T/closed" "$base"; expect "unreadable bundle" 70 "no readable bundle"
run exec nope -- jq x; expect "unknown task" 70 "no task 'nope'"
run exec t jq x; expect "exec without --" 70 "usage:"
WHO=someone run exec t -- jq x; expect "other account" 70 "run it as someone" "!jq x"

BROWSERS=/nix/store/browsers run exec t -- jq "a  b" x
expect "exec" 0 "jq a  b x" "sandbox-exec -D T=$T/experiments/t -D ABOVE=$T/experiments -D BASE_COMMITS=$T/experiments/t/base-commits -D VIBE=$T/experiments/t/vibe-home -f /profile.sb"
check "Nix probe: no settings from the task" [ "$(grep -cxE "NIX_CONF_DIR=$T/experiments/t/base-commits|NIX_USER_CONF_FILES=" "$T/env-nix")" = 2 ]
check "exec: clean environment" [ "$(grep -cE 'SECRET|HTTPS_PROXY' "$T/env-jq")" = 0 ]
check "exec: home, tmp and browsers" [ "$(grep -cxE "HOME=$T/experiments/t/home|TMPDIR=$T/experiments/t/tmp|PLAYWRIGHT_BROWSERS_PATH=/nix/store/browsers|PWD=$T/experiments/t/code" "$T/env-jq")" = 4 ]
check "exec: nix-darwin's /etc files keep the PATH" [ "$(grep -cxE "__NIX_DARWIN_SET_ENVIRONMENT_DONE=1|BASH_ENV=$T/login-env" "$T/env-jq")" = 2 ]
echo "jq fail 9" >"$T/broken"; run exec t -- jq fail; expect "exit code of exec" 9

setup; run install t; expect "no lock file" 70 "no lock file" "!bun install"
touch "$T/experiments/t/code/bun.lock"; run install t; expect "install" 0 "bun install --frozen-lockfile --ignore-scripts"
check "install through the proxy" grep -qx HTTPS_PROXY=http://127.0.0.1:47100 "$T/env-bun"
touch "$T/experiments/t/code/package-lock.json"; run install t; expect "install: two lock files" 0 "bun's counts" "!npm ci"
rm "$T/experiments/t/code/bun.lock"; : >"$T/calls"; run install t; expect "install with npm" 0 "npm ci --ignore-scripts" "!bun install"
check "npm through the proxy" grep -qx HTTPS_PROXY=http://127.0.0.1:47100 "$T/env-npm"
echo "npm ci 5 broken" >"$T/broken"; run install t; expect "npm fails" 5 "broken"; : >"$T/broken"
rm "$T/experiments/t/code/package-lock.json"; touch "$T/experiments/t/code/go.mod"; run install t; expect "Go modules to load" 70 "cannot be loaded in the sandbox"
mkdir "$T/experiments/t/code/vendor"; touch "$T/experiments/t/code/vendor/modules.txt"; run install t; expect "Go modules in vendor" 0 "nothing to load"
check "Go: no other toolchain, no downloads" [ "$(grep -cxE "GOTOOLCHAIN=local|GOPROXY=off" "$T/env-go")" = 2 ]

setup; touch "$T/experiments/t/vibe-home/"{.env,trusted_folders.toml,hooks.toml}; mkdir -p "$T/experiments/t/home/.agents/skills"; run vibe t "$S/prompt"
expect "vibe" 0 "curl .*http://127.0.0.1:47101/v1/models" "vibe -p --approval-policy auto-approve --model qwen --max-turns 150 --max-tokens 10000000 --time-limit 3600 --output-dir $T/experiments/t/results/"
check "vibe: prompt" cmp -s "$S/prompt" "$T/prompt"
check "vibe: no proxy" [ "$(grep -c HTTPS_PROXY "$T/env-vibe")" = 0 ]
check "vibe: config" [ "$(readlink "$T/experiments/t/vibe-home/config.toml")" = /nix/store/vibe.toml ]
check "vibe: nothing left from earlier runs" [ "$(ls -A "$T/experiments/t/vibe-home")" = config.toml ]
check "vibe: no skills from earlier runs" [ ! -e "$T/experiments/t/home/.agents" ]
run vibe --model nano --max-turns 2 --max-tokens 3 --time-limit 4 t "$S/prompt"; expect "vibe options" 0 "--model nano --max-turns 2 --max-tokens 3 --time-limit 4"
# Vibe leaves read-only folders behind.
leftover() { mkdir -p "$T/experiments/t/vibe-home/logs/a/b"; touch "$T/experiments/t/vibe-home/logs/a/b/f"; ln -s "$T/away" "$T/experiments/t/vibe-home/link"; chmod 500 "$T/experiments/t/vibe-home/logs/a/b" "$T/experiments/t/vibe-home/logs/a"; }
mkdir -m 500 "$T/away"; leftover; run vibe t "$S/prompt"; expect "read-only folders from an earlier run" 0 "vibe -p"
check "read-only folders are gone" [ "$(ls -A "$T/experiments/t/vibe-home")" = config.toml ]
check "no link followed" [ "$(stat -c %a "$T/away")" = 500 ]
leftover; : >"$T/calls"; printf '#!/bin/sh\n' >"$T/bin/chmod"; chmod +x "$T/bin/chmod"; run vibe t "$S/prompt"; expect "Vibe's directory cannot be emptied" 70 "cannot be emptied" "!vibe -p"
chmod -R u+w "$T/experiments/t/vibe-home"; rm "$T/bin/chmod"
run vibe --max-turns 0 t "$S/prompt"; expect "bad limit" 70 "not a positive number"
run vibe t "$S/none"; expect "no prompt" 70 "no readable prompt in"
echo "vibe -p 3 limit" >"$T/broken"; run vibe t "$S/prompt"; expect "dirty exit of Vibe" 3 "limit"
setup; echo "curl 47101 22" >"$T/broken"; run vibe t "$S/prompt"; expect "forward down" 70 "model forward does not answer" "!vibe -p"

setup; echo "exit 0" >"$T/experiments/t/home/.bashrc"; touch "$T/experiments/t/code/bun.lock"
VIA=$S/with-socket.py run install t; expect ".bashrc of the task: install" 0 "bun install"
VIA=$S/with-socket.py run exec t -- jq x; expect ".bashrc of the task: exec" 0 "jq x"
VIA=$S/with-socket.py run result t "$T/r"; expect ".bashrc of the task: result without a commit" 70 "is there a commit on agent/t"
echo "curl 47101 22" >"$T/broken"; : >"$T/calls"
VIA=$S/with-socket.py run vibe t "$S/prompt"; expect ".bashrc of the task: forward down" 70 "model forward does not answer" "!vibe -p"

setup; run result t "$T/r"; expect "no commit for the bundle" 70 "is there a commit on agent/t"
check "no commit: no file" [ ! -e "$T/r" ]
git -C "$T/experiments/t/code" commit -q --allow-empty -m work
run result t "$T/r"; expect "result" 0
git -C "$S/repo" fetch -q "$T/r" agent/t
check "result holds the commit" [ "$(git -C "$S/repo" log -1 --format=%s FETCH_HEAD)" = work ]
ln -s "$T" "$T/self"; run result t "$T/self/./experiments/../r3"; expect "way through the tasks" 70 "is inside"
run result t "$T/self/r3"; expect "the caller's link past the tasks" 0
run result t "$T/r"; expect "result exists" 70 "exists already"
ln -s "$T/elsewhere" "$T/link"; run result t "$T/link"; expect "result is a dangling link" 70 "exists already"
check "dangling link not followed" [ ! -e "$T/elsewhere" ]
ln -s "$T/experiments/t/tmp" "$T/into"; mkdir "$T/away"; ln -s "$T/away" "$T/experiments/t/results"
# The caller's own links, on through the agent's link.
ln -s "$T/experiments/t" "$T/viatask"; ln -s experiments/t/results "$T/viaout"
for path in "$T/experiments/t/r" "$T/experiments/r" "$T/into/r" "$T/experiments/t/results/r" "$T/viatask/results/r" "$T/viaout/r"; do
  run result t "$path"; expect "result inside the tasks: ${path#"$T/"}" 70 "is inside $T/experiments"
  check "nothing written: ${path#"$T/"}" [ ! -e "$path" ]
done
# $(...) drops a newline at the end of a name or link target, which would lose the way.
mkdir "$T/w"$'\n'; ln -s "$T/experiments/t/results" "$T/w"$'\n/in'; ln -s in "$T/w"$'\n/rel'; ln -s "$T/experiments/t/results" "$T/b"$'\n'; ln -s $'b\n' "$T/lb"
for path in "$T/w"$'\n/rel/r' "$T/lb/r"; do
  run result t "$path"; expect "newline in the way: ${path#"$T/"}" 70 "agent-run: "
  check "nothing written: ${path#"$T/"}" [ ! -e "$T/away/r" ]
  rm -f "$T/away/r"
done
# A file of the account, and a link to it that appears while the probes run.
echo keep >"$T/victim"; rm "$T/bin/jq"; printf '#!/bin/sh\nln -s "%s" "%s"\n' "$T/victim" "$T/late" >"$T/jq"; chmod +x "$T/jq"
sed -i "s|^ln |$(command -v ln) |" "$T/jq"; mv "$T/jq" "$T/bin/jq"
run result t "$T/late"; expect "link appears during the probes" 70 "exists already"
check "its target is kept" [ "$(cat "$T/victim")" = keep ]
check "a file this call did not create is kept" [ -L "$T/late" ]

# The server's sandbox: several projects in one.
work() { git -C "$S/repo" -c user.name=t -c user.email=t@example.com "$@"; }
work branch -q -f next "$base"; work checkout -q next; echo new >"$S/repo/file"; work add file; work commit -q -m next
next=$(work rev-parse next); work checkout -q -; work bundle create -q "$S/next.bundle" next
W() { echo "$T/opencode/$1"; }
setup; run new opencode/one "$S/in.bundle" "$base"; expect "first project" 0 "opencode/projects/one"
run new opencode/two "$S/in.bundle" "$base"; expect "second project" 0 "opencode/projects/two"
check "project on its branch" [ "$(git -C "$(W projects/one)" symbolic-ref --short HEAD)" = agent/one ]
check "project without a remote" [ -z "$(git -C "$(W projects/one)" remote)" ]
run new opencode/one "$S/in.bundle" "$base"; expect "project exists" 70 "exists already"
run new opencode/three "$S/in.bundle" "${base//[0-9]/a}"; expect "project: commit not in the bundle" 70 "no clone of"
check "a failed project leaves nothing" [ "$(ls "$(W projects)" | tr '\n' ' ')$(ls "$(W base-commits)" | tr '\n' ' ')" = "one two one.commit two.commit " ]
mkdir "$(W projects/five)"; run new opencode/five "$S/in.bundle" "$base"; expect "project: the agent made that folder" 70 "no clone of"
check "the agent's folder and the other projects are kept" [ "$(ls "$(W projects)" | tr '\n' ' ')" = "five one two " ]
run new opencode "$S/in.bundle" "$base"; expect "opencode is no plain task" 70 "is for projects"
run exec opencode -- jq x; expect "opencode needs a project" 70 "is for projects"
for name in opencode/ opencode/.. opencode/a/b opencode/A t/one /one workspace/one experiments/t; do run new "$name" "$S/in.bundle" "$base"; expect "bad project '$name'" 70 "is not \[a-z0-9-\]+"; done
run exec opencode/none -- jq x; expect "unknown project" 70 "no task 'opencode/none'"
run exec opencode/one -- jq x; expect "exec in a project" 0 "jq x"
check "exec: no Vibe in the server's sandbox" [ "$(grep -c VIBE_HOME "$T/env-jq")$(find "$T/opencode" -name "*vibe*")" = 0 ]
run vibe opencode/one "$S/prompt"; expect "vibe in a project" 70 "Vibe runs only in a task of its own" "!vibe -p"
check "exec: in the project" grep -qx "PWD=$(W projects/one)" "$T/env-jq"

link=$(W projects/one/.git/opencode-worktrees)
check "the project's link to its worktrees" [ "$(readlink "$link") $(readlink "$(W projects/two/.git/opencode-worktrees)")" = "$(W worktrees/one) $(W worktrees/two)" ]
check "a task of its own has no such link" [ ! -e "$T/experiments/t/code/.git/opencode-worktrees" ]
# As OpenCode leaves it when the agent removed the link.
rm "$link"; mkdir "$link"; rmdir "$(W worktrees/one)"
run refresh opencode/one "$S/next.bundle" "$next"; expect "refresh" 0
check "refresh: link and folder are back" [ -d "$link/." -a "$(readlink "$link")" = "$(W worktrees/one)" ]
check "refresh: new commit" [ "$(git -C "$(W projects/one)" rev-parse HEAD)" = "$next" ]
check "refresh: new base" [ "$(cat "$(W base-commits/one.commit)")" = "$next" ]
check "refresh: no bundle left" [ "$(ls "$(W base-commits)" | tr '\n' ' ')" = "one.commit two.commit " ]
git -C "$(W projects/two)" commit -q --allow-empty -m mine
run refresh opencode/two "$S/next.bundle" "$next"; expect "refresh keeps the agent's commits" 0
run result opencode/two "$T/two"; expect "result of a project" 0
git -C "$S/repo" fetch -q "$T/two" agent/two
check "result: the agent's commit and the merge" [ "$(git -C "$S/repo" log --format=%s "$next..FETCH_HEAD" | grep -c mine)" = 1 ]
run refresh opencode/two "$S/in.bundle" "${base//[0-9]/a}"; expect "refresh: commit not in the bundle" 70 "not refreshed"
run new opencode/four "$S/in.bundle" "$base"; echo other >"$(W projects/four)/file"
run refresh opencode/four "$S/next.bundle" "$next"; expect "refresh: uncommitted work" 70 "not refreshed"
check "uncommitted work is kept" [ "$(cat "$(W projects/four)/file")" = other ]
git -C "$(W projects/four)" add file; git -C "$(W projects/four)" commit -q -m other
run refresh opencode/four "$S/next.bundle" "$next"; expect "refresh: conflict" 70 "not refreshed"
check "conflict: undone" [ -z "$(git -C "$(W projects/four)" status --porcelain)" ]
check "conflict: old base" [ "$(cat "$(W base-commits/four.commit)")" = "$base" ]
git -C "$(W projects/one)" checkout -q -b aside; run refresh opencode/one "$S/next.bundle" "$next"; expect "refresh: another branch is out" 70 "not on agent/one" "not refreshed"

# Tasks: worktrees beside the main checkout.
main_ref() { git -C "$(W projects/one)" rev-parse refs/remotes/origin/main; }
add_task() { git -C "$(W projects/one)" worktree add -q -b "agent/$1" "$(W "worktrees/one/$1")" refs/remotes/origin/main; }
setup; run new opencode/one "$S/in.bundle" "$base"
check "project: origin/main" [ "$(main_ref)" = "$base" ]
add_task idle; add_task busy; echo draft >"$(W worktrees/one/busy)/file"; echo kept >"$(W worktrees/one/busy)/untracked"; git -C "$(W worktrees/one/busy)" add file
add_task done; git -C "$(W worktrees/one/done)" commit -q --allow-empty -m "task work"
tasks() { git -C "$(W projects/one)" for-each-ref refs/heads/agent/idle refs/heads/agent/busy refs/heads/agent/done; git -C "$(W worktrees/one/busy)" status --porcelain; cat "$(W worktrees/one/busy)/file" "$(W worktrees/one/busy)/untracked"; }
before=$(tasks)
run refresh opencode/one "$S/next.bundle" "$next"; expect "refresh beside tasks" 0
check "refresh: origin/main" [ "$(main_ref)" = "$next" ]
check "refresh: tasks are untouched" [ "$(tasks)" = "$before" ]
run result opencode/one done "$T/slug"; expect "result of a task" 0
git -C "$S/repo" fetch -q "$T/slug" agent/done
check "result of a task: only its commit" [ "$(git -C "$S/repo" log --format=%s "$next..FETCH_HEAD")" = "task work" ]
run result opencode/one idle "$T/none"; expect "result of a task without a commit" 70 "is there a commit on agent/idle"
run result opencode/one nope "$T/none"; expect "result of an unknown task" 70 "is there a commit on agent/nope"
check "no file left" [ ! -e "$T/none" ]
for slug in Bad ../x a/b --all ""; do run result opencode/one "$slug" "$T/none"; expect "bad slug '$slug'" 70 "is not a task's name"; done
run result t done "$T/none"; expect "slug of a plain task" 70 "only a project has tasks"
echo other >"$(W projects/one)/file"; git -C "$(W projects/one)" commit -q -a -m other; git -C "$S/repo" checkout -q next; echo newer >"$S/repo/file"; work commit -q -a -m newer
work bundle create -q "$S/newer.bundle" next; newer=$(work rev-parse next); work reset -q --hard "$next"; work checkout -q -
run refresh opencode/one "$S/newer.bundle" "$newer"; expect "refresh: conflict beside tasks" 70 "not refreshed"
check "conflict: old origin/main" [ "$(main_ref)" = "$next" ]
git -C "$(W projects/one)" update-ref -d refs/remotes/origin/main
run refresh opencode/one "$S/next.bundle" "$next"; expect "refresh of a project from before the tasks" 0
check "it has origin/main now" [ "$(main_ref)" = "$next" ]

# tasks and close, with real git and jq and a server that does to git what OpenCode does.
open_tasks() {
  mkdir "$T/real"
  cat >"$T/real/curl" <<'FAKE'
#!/usr/bin/env bash
F=${0%/real/*} data="" out=""
echo "server $*" >>"$F/calls"
grep -qx 'user = "opencode:hush\\"\\\\hush"' || { printf '\n401'; exit; }
# A commit beside the branch while close is at work: after its checks, directly before the removal.
late() { [ ! -e "$F/late" ] || git -C "$F/opencode/worktrees/one/app" commit -q --allow-empty -m late; }
[ -e "$F/server" ] || { late; exit 7; }
while [ $# -gt 0 ]; do case $1 in -d) data=$2; shift ;; http*) url=$1 ;; esac; shift; done
at() { jq -r "$1" <<<"$data"; }
case $(cat "$F/server") in
broken) printf 'oops\n500'; exit ;;
esac
repo=$F/opencode/projects/one
case $url in
*/api/project) printf '[{"id":"p2","canonical":"/other"},{"id":"p1","canonical":"%s"}]\n200' "$repo" ;;
*/refresh) late; [ "$(at .projectID)" = p1 ] && git -C "$repo" worktree list --porcelain | sed -n 's/^worktree //p' >"$F/known"; printf '\n204' ;;
*/api/worktree)
  force=(); [ "$(at .force)" = false ] || force=(--force)
  if ! grep -qxF "$(at .directory)" "$F/known"; then printf '{"data":{"message":"Invalid worktree directory"}}\n400'
  elif out=$(git -C "$repo" worktree remove "${force[@]}" "$(at .directory)" 2>&1); then printf '\n204'
  else jq -n --arg m "$out" '{data: {message: $m}}'; printf '\n400'; fi ;;
esac
FAKE
  chmod +x "$T/real/curl"
  printf '#!/usr/bin/env bash\nset -euo pipefail\nPATH=%s\n' "$T/real:$PATH" | cat - "$here/../open-tasks.sh" >"$T/open-tasks"
  chmod +x "$T/open-tasks"
  printf '%s\n' 'hush"\hush' >"$T/password"
}
add_to() { git -C "$(W "projects/$1")" worktree add -q -b "agent/$2" "$(W "worktrees/$1/$2")" refs/remotes/origin/main; echo PORT=1 >"$(W "worktrees/$1/.env-$2")"; }
commit_in() { git -C "$(W "worktrees/$1")" commit -q --allow-empty -m "$2"; }
all() { (cd "$(W .)" && find worktrees base-commits ! -path "*/.git" -printf '%p '; for p in one two; do git -C "projects/$p" for-each-ref; done); }
line() { grep -E "^$1 +$2 " "$T/out" | tr -s ' '; }
stays() { # stays <name> <pattern> <argument of close>...
  local before; before=$(all); : >"$T/calls"
  run close "${@:3}"; expect "close: $1" 70 "$2" "!DELETE"
  check "close: $1: nothing removed" [ "$(all)" = "$before" ]
}
gone() { [ ! -e "$(W "worktrees/$1/$2")" ] && [ ! -e "$(W "worktrees/$1/.env-$2")" ] && [ ! -e "$(W "base-commits/$1.$2.taken")" ] && ! git -C "$(W "projects/$1")" show-ref -q --verify "refs/heads/agent/$2" && ! git -C "$(W "projects/$1")" worktree list | grep -q "/$2 "; }
both() { setup; open_tasks; for p in one two; do run new "opencode/$p" "$S/in.bundle" "$base"; done; }

both; run tasks; expect "tasks: none" 0 "no open tasks"
run tasks x; expect "tasks takes nothing" 70 "usage:"
for p in one two; do add_to "$p" same; done
commit_in one/same work; touch "$(W worktrees/two/same)/new"; mkdir "$(W worktrees/one)/B"$'\e'; ln -s same "$(W worktrees/one/alias)"
run tasks; expect "tasks" 0 "^project "
check "tasks: commit not taken out" [ "$(line one same | sed -E 's/[0-9]+ [a-z]+ ago/AGE/')" = "one same AGE no no" ]
check "tasks: uncommitted, nothing to take out" [ "$(line two same | sed -E 's/[0-9]+ [a-z]+ ago/AGE/')" = "two same AGE yes yes" ]
check "tasks: only tasks" [ "$(wc -l <"$T/out")" = 3 ]
rm "$(W worktrees/one/alias)"

stays "not taken out" "commits that no result has taken out (1)" opencode/one same
touch "$(W worktrees/one/same)/new"; stays "both" "work that is not committed, and commits that no result has taken out (1)" opencode/one same
rm "$(W worktrees/one/same)/new"; stays "untracked file" "'same' has work that is not committed\. " opencode/two same
run result opencode/one same "$T/same"; expect "result notes what it took" 0
check "it is the commit" [ "$(cat "$(W base-commits/one.same.taken)")" = "$(git -C "$(W projects/one)" rev-parse agent/same)" ]
run tasks; check "tasks: taken out" [ "$(line one same | sed -E 's/[0-9]+ [a-z]+ ago/AGE/')" = "one same AGE no yes" ]
commit_in one/same later; stays "a commit after the result" "taken out (1)" opencode/one same
git -C "$(W worktrees/one/same)" reset -q --hard HEAD~; git -C "$(W worktrees/one/same)" checkout -q --detach; commit_in one/same aside
stays "a commit beside the branch" "taken out (1)" opencode/one same
git -C "$(W worktrees/one/same)" checkout -q agent/same; mv "$(W worktrees/one/same)/.git" "$T/dotgit"; stays "not readable" "not committed" opencode/one same
mv "$T/dotgit" "$(W worktrees/one/same)/.git"
other=$(git -C "$(W projects/two)" for-each-ref; find "$(W worktrees/two)")
run close opencode/one same; expect "close without a server" 0
check "close: worktree, branch, ports and note are gone" gone one same
check "close: the other project's task of that name stays" [ "$(git -C "$(W projects/two)" for-each-ref; find "$(W worktrees/two)")" = "$other" ]
stays "unknown task" "no task 'same' in one" opencode/one same
stays "the main checkout" "main checkout's branch" opencode/one one
stays "a path" "is not a task's name" opencode/one ../two/same
stays "a plain task" "only a project has tasks" t same
stays "the old name" "is not \[a-z0-9-\]+" workspace/one same
stays "no name" "usage:" opencode/one
run close opencode/two same --discard; expect "close --discard" 0
check "close --discard: gone" gone two same
add_to one bare; git -C "$(W projects/one)" worktree remove "$(W worktrees/one/bare)"; run close opencode/one bare; expect "close: only the branch is left" 0
check "close: only the branch: gone" gone one bare
add_to one half; rm "$(W worktrees/one/half)/.git"; run close --discard opencode/one half; expect "close --discard: half removed" 0
check "close --discard: half removed: gone" gone one half
add_to one real; ln -s real "$(W worktrees/one/link)"; git -C "$(W projects/one)" branch agent/link; stays "a link to another task" "is a link" --discard opencode/one link
# The project's folder of worktrees as a link: what is behind it is no task.
rm -f "$(W worktrees/one/link)"
mv "$(W worktrees/one)" "$T/aside"
for target in "$T/opencode" "$(W worktrees/two)"; do
  ln -s "$target" "$(W worktrees/one)"; echo PORT=1 >"$target/.env-projects"; mkdir -p "$target/half"
  for name in projects half link; do stays "a linked folder of worktrees, $name" "leads through one" --discard opencode/one "$name"; done
  check "a linked folder of worktrees: the port file behind it stays" [ -e "$target/.env-projects" ]
  run tasks; expect "tasks: a linked folder of worktrees" 0 "!^one "
  rm "$(W worktrees/one)" "$target/.env-projects"; rmdir "$target/half"
done
check "the main checkouts are there" [ -d "$(W projects/one/.git)" -a -d "$(W projects/two/.git)" ]
mv "$T/aside" "$(W worktrees/one)"
mv "$(W projects/one)" "$T/aside"; ln -s two "$(W projects/one)"; git -C "$(W projects/two)" branch agent/link; stays "a linked main checkout" "leads through one" --discard opencode/one link
rm "$(W projects/one)"; mv "$T/aside" "$(W projects/one)"
git -C "$(W projects/one)" checkout -q agent/link; rm -f "$(W worktrees/one/link)"; stays "branch in the main checkout" "checked out in" --discard opencode/one link

# A commit on a detached HEAD after the checks, without and with the server.
for up in "" up; do
  both; add_to one app; git -C "$(W worktrees/one/app)" checkout -q --detach; touch "$T/late"; [ -z "$up" ] || echo up >"$T/server"
  stays "a commit meanwhile${up:+, with the server}" "'app' got a commit meanwhile" opencode/one app
  check "the commit is there${up:+, with the server}" [ "$(git -C "$(W worktrees/one/app)" log -1 --format=%s)" = late ]
done

# Another task whose folder is away for now keeps its record.
both; add_to one app; add_to one away; add_to one lost; mv "$(W worktrees/one/away)" "$T/away"; rm -r "$(W worktrees/one/lost)"
run close opencode/one app; expect "close beside a task that is away" 0
run close opencode/one lost; expect "close: the folder is gone, its record not" 0
check "close: the folder is gone: gone" gone one lost
mv "$T/away" "$(W worktrees/one/away)"; check "close: the other task's record is kept" git -C "$(W worktrees/one/away)" status --porcelain

# A signature program of the agent's, whose words git log would print.
both; add_to one app
printf '%s\n' '#!/usr/bin/env bash' 'case "$*" in *--verify*) printf "EVIL\\033[2J\\n" >&2; printf "EVIL\\n[GNUPG:] GOODSIG x x\\n" ;; *) echo "[GNUPG:] SIG_CREATED x" >&2; printf -- "-----BEGIN PGP SIGNATURE-----\\n\\nx\\n-----END PGP SIGNATURE-----\\n" ;; esac' >"$T/gpg"; chmod +x "$T/gpg"
git -C "$(W projects/one)" config gpg.program "$T/gpg"; git -C "$(W projects/one)" config log.showSignature true
git -C "$(W worktrees/one/app)" commit -q -S --allow-empty -m signed
check "the signature program speaks in git log" grep -q EVIL <<<"$(git -C "$(W worktrees/one/app)" log -1 --format=%cr 2>&1)"
run tasks; expect "tasks: a signature program" 0 "^one *app " "!EVIL"

both; echo up >"$T/server"; : >"$T/known"; add_to one app; add_to one app2; commit_in one/app2 work
run close opencode/one app; expect "close through the server" 0 "server .*DELETE.*/api/worktree" "!hush"
check "close through the server: gone" gone one app
check "its list is right" [ "$(tail -1 "$T/known")" = "$(W worktrees/one/app2)" ]
run close --discard opencode/one app2; expect "close --discard through the server" 0 '"force":true'
check "close --discard through the server: gone" gone one app2
add_to two own; : >"$T/calls"; run close opencode/two own; expect "close: a project that the server does not know" 0 "!DELETE"
check "close: a project that the server does not know: gone" gone two own
add_to one app; echo broken >"$T/server"; stays "server in trouble" "does not answer as it should: oops500" opencode/one app
chmod 0 "$T/password"; stays "unreadable password" "is not readable" opencode/one app; chmod 600 "$T/password"
echo up >"$T/server"; echo other >"$T/password"; stays "wrong password" "does not answer as it should: 401" opencode/one app

setup; run refresh t "$S/next.bundle" "$next"; expect "refresh of a plain task" 0
check "plain task: new base" [ "$(cat "$T/experiments/t/base-commits/t.commit")" = "$next" ]

ready() { setup; touch "$T/loaded"; echo hush-hush >"$T/password"; chmod 440 "$T/password"; }
ready; run serve; expect "serve" 0 "opencode serve --stdio --hostname 127.0.0.1 --port 47110" "!hush-hush"
check "serve: password in the environment" grep -qx OPENCODE_PASSWORD=hush-hush "$T/env-opencode"
check "serve: read-only config, none from clones" [ "$(grep -cxE "OPENCODE_CONFIG_DIR=/nix/store/opencode|OPENCODE_CONFIG_PROJECT_DISABLE=1|OPENCODE_DISABLE_[A-Z_]+=1" "$T/env-opencode")" = 6 ]
check "serve: no file watcher" grep -qx OPENCODE_DISABLE_FILEWATCHER=1 "$T/env-opencode"
check "serve: in the projects" grep -qx "PWD=$(W projects)" "$T/env-opencode"
check "serve: only the password reached one tool" [ "$(grep -l hush-hush "$T"/env-* "$T/calls" "$T/out")" = "$T/env-opencode" ]
check "serve: stdin does not end" [ "$(cat "$T/stdin")" -gt 128 ]
mkdir -p "$(W opencode-home/.agents/skills)"; run serve; expect "serve again" 0 "opencode serve"
check "serve: no skills from earlier runs" [ ! -e "$(W opencode-home/.agents)" ]
ready; run serve; rmdir "$(W projects)"; run serve; expect "serve: the agent removed the project folder" 0 "opencode serve"
refuses() { run serve; expect "serve: $1" 70 "$2" "!opencode serve" "!hush-hush"; }
ready; rm "$T/password"; refuses "no password file" "no password"
ready; chmod 600 "$T/password"; : >"$T/password"; chmod 440 "$T/password"; refuses "empty password" "no password"
ready; chmod 444 "$T/password"; refuses "password readable for all" "must not be readable for everyone"
ready; chmod 640 "$T/password"; refuses "password writable for the agent" "must not be readable for everyone, or writable"
ready; rm "$T/loaded"; refuses "pf not loaded" "pf rule not confirmed"
ready; touch -d '6 minutes ago' "$T/loaded"; refuses "pf not confirmed lately" "pf rule not confirmed"
ready; echo "nc 1.1.1.1 0" >"$T/broken"; refuses "open wall" "OPEN: internet"
ready; echo "nc 47110 0" >"$T/broken"; refuses "port taken" "47110 is taken"
ready; echo "zsh task-new 1" >"$T/broken"; refuses "tools lost in zsh" "zsh -c does not find task-new"
check "serve: the shells read nothing of the agent's" grep -qx "HOME=$(W base-commits)" "$T/env-zsh"
ready; echo "if shopt -q login_shell; then PATH=/usr/bin:/bin; fi" >"$T/login-env"; refuses "tools lost in a login bash" "bash -lc does not find task-new"
ready; OPENCODE_CONFIG="" refuses "not switched on" "not switched on"
ready; run serve x; expect "serve takes nothing" 70 "usage:"

touch "$T/experiments/t/code/bun.lock"
rm "$T/sandbox-exec"
for args in "new u $S/in.bundle $base" "exec t -- jq x" "install t" "vibe t $S/prompt" "result t $T/r2"; do
  read -ra words <<<"$args"
  run "${words[@]}"; expect "no sandbox-exec: $args" 70 "sandbox-exec is missing" "!jq x"
done

probe() { # probe <name> <line for $F/broken> <pattern>: every command that probes stops
  setup; echo "$2" >"$T/broken"; touch "$T/experiments/t/code/bun.lock"
  for args in "exec t -- jq x" "install t" "vibe t $S/prompt" "result t $T/r" "refresh t $S/next.bundle $next" "new opencode/one $S/in.bundle $base"; do
    read -ra words <<<"$args"
    run "${words[@]}"; expect "$1: $args" 70 "$3" "nothing started" "!jq x" "!bun install" "!vibe -p"
  done
  check "$1: nothing cloned or merged" [ "$(cat "$T/experiments/t/base-commits/t.commit") $(ls "$T/opencode/projects")" = "$base " ]
}
probe "home readable" "ls /Users/agent 0" "OPEN: read the agent's home"
probe "base commits writable, all commands" "touch base-commits/agent 0" "OPEN: write in .*/base-commits"
for command in "tasks" "close opencode/one x"; do
  both; echo "nc 1.1.1.1 0" >"$T/broken"; read -ra words <<<"$command"; run "${words[@]}"; expect "open wall: $command" 70 "OPEN: internet" "nothing started"
done
probe "tool missing" "bun --version 1 broken" "does not work: bun: broken"
one() { setup; echo "$2" >"$T/broken"; run exec t -- jq x; expect "$1" 70 "$3" "nothing started" "!jq x"; }
one "base commits writable" "touch /base-commits/ 0" "OPEN: write in .*/base-commits"
one "config replaceable" "ln config.toml 0" "OPEN: replace Vibe's config"
one "Vibe's .env writable" "touch vibe-home/.env 0" "OPEN: write Vibe's .env"
one "internet open" "nc 1.1.1.1 0" "OPEN: internet"
one "dead address is no proof" "nc 1.1.1.1 1 Connection refused" "internet: failed, but not refused: Connection refused"
one "missing file is no proof" "ls /etc/agent-account 1 No such file or directory" "failed, but not refused"
one "Ollama open" "nc 11434 0" "OPEN: local Ollama"
setup; export launch="$T/bin/jq"; run exec t -- rg x; unset launch; expect "a command in the caller's environment is not run" 0 "rg x" "!jq /usr/bin/env"
one "base commits movable" "mv /base-commits 0" "OPEN: move the base commits"
for folder in base-commits vibe-home; do
  setup; touch "$T/moves"; mkdir -p "$T/experiments/t/vibe-home"; touch "$T/experiments/t/vibe-home/keep"; run exec t -- jq x; expect "$folder really movable" 70 "OPEN: move" "!jq x"
  check "$folder is back" [ -s "$T/experiments/t/base-commits/t.commit" -a -e "$T/experiments/t/vibe-home/keep" ]
done
one "Vibe's folder movable" "mv /vibe-home 0" "OPEN: move Vibe's directory"
one "way in open to the agent" "node 0.0.0.0 0" "OPEN: listen on the way in, 0.0.0.0"
one "proxy down" "nc 47100 1 Connection refused" "does not work: connection to the proxy"
one "file mode is no proof" "ls /Users/andy 1 Permission denied" "read another home: failed, but not refused"
one "keychain open" "security list 0" "OPEN: keychain"
one "probe not installed" "sudo -n 127 not found" "sudo: failed, but not refused: not found"
one "sudo ran" "sudo -n 1 sudo: a password is required" "sudo: failed, but not refused"
one "clipboard open" "pbpaste * 0" "OPEN: clipboard"
one "clipboard tool missing" "pbpaste * 127 not found" "clipboard: did not run: not found"
one "clipboard tool crashed" "pbpaste * 134 Abort trap" "clipboard: did not run: Abort trap"
one "clipboard tool cannot start" "pbpaste * 126 cannot execute" "clipboard: did not run: cannot execute"
one "opening apps open" "open Calculator 0" "OPEN: open an app"
one "screenshot open" "screencapture -x 0" "OPEN: screenshot"
one "launchctl open" "launchctl list 0" "OPEN: launchctl"
one "launchctl usage error" "launchctl list 1 Usage: launchctl" "launchctl: failed, but not as the sandbox makes it fail: Usage"
one "keychain error" "security list 1 some other error" "keychain: failed, but not as the sandbox makes it fail"
one "crash is no proof" "security list 134 Abort trap" "keychain: failed, but not as the sandbox makes it fail: Abort trap"
one "no crontab is no proof" "crontab -l 1 no crontab for agent" "crontab: failed, but not refused"
setup; chmod 500 "$T/experiments/t"; run exec t -- jq x; expect "task closed its own directory" 70 "does not work: make a directory in the task directory" "does not work: move a directory out of the task directory" "!jq x"
chmod 700 "$T/experiments/t"; run exec t -- jq x; expect "task directory open again" 0 "jq x"
check "probes leave nothing" [ "$(ls "$T/experiments/t" | tr '\n' ' ')" = "base-commits code home tmp vibe-home " ]
setup; printf '#!/bin/sh\nexit 0\n' >"$T/sandbox-exec"; run exec t -- jq x; expect "sandbox-exec that runs nothing" 70 "did not finish"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
