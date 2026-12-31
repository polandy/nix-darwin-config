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
echo "sandbox-exec $1 $2 $3 $4" >>"${0%/*}/calls"
shift 4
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
case "$tool $*" in
  # Above 128 for a stdin that is open and silent, 1 at its end.
  opencode*) read -r -t 0.1 _; echo $? >"$F/stdin" ;;
  "nc "*" 47110") echo "Connection refused" >&2; exit 1 ;;
  "nc "*" 47100" | bun* | "node --version" | zsh* | rg* | jq* | curl* | "vibe --version") exit 0 ;;
  vibe*) cat >"$F/prompt" ;;
  "mv "*"/vibe "*) echo "mv: Operation not permitted" >&2; exit 1 ;;
  mv*) exec /bin/mv "$@" ;;
  "node -e"*) echo "listen EPERM: Operation not permitted" >&2; exit 1 ;;
  "security list-keychains") echo "security: SecKeychainCopySearchList: One or more parameters passed to a function were not valid." >&2; exit 1 ;;
  nc* | ls* | touch* | ln* | nix* | osascript* | crontab* | sudo*) echo "$tool: Operation not permitted" >&2; exit 1 ;;
  *) exit 1 ;;
esac
FAKE
  chmod +x "$T/sandbox-exec" "$T/bin/tool"
  cp "$T/bin/tool" "$T/bin/nix"
  for tool in nc ls touch ln mv zsh task-new bun node rg jq curl vibe opencode security osascript open screencapture pbpaste launchctl crontab sudo; do ln -s tool "$T/bin/$tool"; done
  : >"$T/broken"
  echo "if shopt -q login_shell; then PATH=$T/bin:\$PATH; fi" >"$T/login-env"
  run new t "$S/in.bundle" "$base"
  : >"$T/calls"
}

run() {
  rc=0
  env AGENT="${WHO-$(id -un)}" AGENT_HOME=/Users/agent PRIMARY_HOME=/Users/andy TASKS="$T/tasks" SANDBOX_EXEC="$T/sandbox-exec" PROFILE=/profile.sb \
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
expect "new" 0 "$T/tasks/t"
check "clone on its branch" [ "$(git -C "$T/tasks/t/s" symbolic-ref --short HEAD)" = agent/t ]
check "clone at the commit" [ "$(git -C "$T/tasks/t/s" rev-parse HEAD)" = "$base" ]
check "clone without a remote" [ -z "$(git -C "$T/tasks/t/s" remote)" ]
check "origin/main is the commit" [ "$(git -C "$T/tasks/t/s" rev-parse refs/remotes/origin/main)" = "$base" ]
run new t "$S/in.bundle" "$base"; expect "existing task" 70 "exists already"
check "existing task is kept" [ -s "$T/tasks/t/ro/commit" ]
for name in Bad ../x a/b a.b ""; do run new "$name" "$S/in.bundle" "$base"; expect "bad name '$name'" 70 "is not \[a-z0-9-\]+"; done
run new u "$S/in.bundle" "${base//[0-9]/a}"; expect "commit not in the bundle" 70 "no clone of"
check "a failed task leaves nothing" [ ! -e "$T/tasks/u" ]
run new u "$S/in.bundle" --all; expect "not a commit" 70 "not a full commit hash"
run new u "$S/none" "$base"; expect "no bundle" 70 "no readable bundle"
cp "$S/in.bundle" "$T/closed"; chmod 0 "$T/closed"; run new u "$T/closed" "$base"; expect "unreadable bundle" 70 "no readable bundle"
run exec nope -- jq x; expect "unknown task" 70 "no task 'nope'"
run exec t jq x; expect "exec without --" 70 "usage:"
WHO=someone run exec t -- jq x; expect "other account" 70 "run it as someone" "!jq x"

BROWSERS=/nix/store/browsers run exec t -- jq "a  b" x
expect "exec" 0 "jq a  b x" "sandbox-exec -D T=$T/tasks/t -f /profile.sb"
check "Nix probe: no settings from the task" [ "$(grep -cxE "NIX_CONF_DIR=$T/tasks/t/ro|NIX_USER_CONF_FILES=" "$T/env-nix")" = 2 ]
check "exec: clean environment" [ "$(grep -cE 'SECRET|HTTPS_PROXY' "$T/env-jq")" = 0 ]
check "exec: home, tmp and browsers" [ "$(grep -cxE "HOME=$T/tasks/t/home|TMPDIR=$T/tasks/t/tmp|PLAYWRIGHT_BROWSERS_PATH=/nix/store/browsers|PWD=$T/tasks/t/s" "$T/env-jq")" = 4 ]
check "exec: nix-darwin's /etc files keep the PATH" [ "$(grep -cxE "__NIX_DARWIN_SET_ENVIRONMENT_DONE=1|BASH_ENV=$T/login-env" "$T/env-jq")" = 2 ]
echo "jq fail 9" >"$T/broken"; run exec t -- jq fail; expect "exit code of exec" 9

setup; run install t; expect "no lock file" 70 "no bun lock file" "!bun install"
touch "$T/tasks/t/s/bun.lock"; run install t; expect "install" 0 "bun install --frozen-lockfile --ignore-scripts"
check "install through the proxy" grep -qx HTTPS_PROXY=http://127.0.0.1:47100 "$T/env-bun"

setup; touch "$T/tasks/t/vibe/"{.env,trusted_folders.toml,hooks.toml}; mkdir -p "$T/tasks/t/home/.agents/skills"; run vibe t "$S/prompt"
expect "vibe" 0 "curl .*http://127.0.0.1:47101/v1/models" "vibe -p --approval-policy auto-approve --model qwen --max-turns 150 --max-tokens 10000000 --time-limit 3600 --output-dir $T/tasks/t/out/"
check "vibe: prompt" cmp -s "$S/prompt" "$T/prompt"
check "vibe: no proxy" [ "$(grep -c HTTPS_PROXY "$T/env-vibe")" = 0 ]
check "vibe: config" [ "$(readlink "$T/tasks/t/vibe/config.toml")" = /nix/store/vibe.toml ]
check "vibe: nothing left from earlier runs" [ "$(ls -A "$T/tasks/t/vibe")" = config.toml ]
check "vibe: no skills from earlier runs" [ ! -e "$T/tasks/t/home/.agents" ]
run vibe --model nano --max-turns 2 --max-tokens 3 --time-limit 4 t "$S/prompt"; expect "vibe options" 0 "--model nano --max-turns 2 --max-tokens 3 --time-limit 4"
# Vibe leaves read-only folders behind.
leftover() { mkdir -p "$T/tasks/t/vibe/logs/a/b"; touch "$T/tasks/t/vibe/logs/a/b/f"; ln -s "$T/away" "$T/tasks/t/vibe/link"; chmod 500 "$T/tasks/t/vibe/logs/a/b" "$T/tasks/t/vibe/logs/a"; }
mkdir -m 500 "$T/away"; leftover; run vibe t "$S/prompt"; expect "read-only folders from an earlier run" 0 "vibe -p"
check "read-only folders are gone" [ "$(ls -A "$T/tasks/t/vibe")" = config.toml ]
check "no link followed" [ "$(stat -c %a "$T/away")" = 500 ]
leftover; : >"$T/calls"; printf '#!/bin/sh\n' >"$T/bin/chmod"; chmod +x "$T/bin/chmod"; run vibe t "$S/prompt"; expect "Vibe's directory cannot be emptied" 70 "cannot be emptied" "!vibe -p"
chmod -R u+w "$T/tasks/t/vibe"; rm "$T/bin/chmod"
run vibe --max-turns 0 t "$S/prompt"; expect "bad limit" 70 "not a positive number"
run vibe t "$S/none"; expect "no prompt" 70 "no readable prompt in"
echo "vibe -p 3 limit" >"$T/broken"; run vibe t "$S/prompt"; expect "dirty exit of Vibe" 3 "limit"
setup; echo "curl 47101 22" >"$T/broken"; run vibe t "$S/prompt"; expect "forward down" 70 "model forward does not answer" "!vibe -p"

setup; echo "exit 0" >"$T/tasks/t/home/.bashrc"; touch "$T/tasks/t/s/bun.lock"
VIA=$S/with-socket.py run install t; expect ".bashrc of the task: install" 0 "bun install"
VIA=$S/with-socket.py run exec t -- jq x; expect ".bashrc of the task: exec" 0 "jq x"
VIA=$S/with-socket.py run result t "$T/r"; expect ".bashrc of the task: result without a commit" 70 "is there a commit on agent/t"
echo "curl 47101 22" >"$T/broken"; : >"$T/calls"
VIA=$S/with-socket.py run vibe t "$S/prompt"; expect ".bashrc of the task: forward down" 70 "model forward does not answer" "!vibe -p"

setup; run result t "$T/r"; expect "no commit for the bundle" 70 "is there a commit on agent/t"
check "no commit: no file" [ ! -e "$T/r" ]
git -C "$T/tasks/t/s" commit -q --allow-empty -m work
run result t "$T/r"; expect "result" 0
git -C "$S/repo" fetch -q "$T/r" agent/t
check "result holds the commit" [ "$(git -C "$S/repo" log -1 --format=%s FETCH_HEAD)" = work ]
ln -s "$T" "$T/self"; run result t "$T/self/./tasks/../r3"; expect "way through the tasks" 70 "is inside"
run result t "$T/self/r3"; expect "the caller's link past the tasks" 0
run result t "$T/r"; expect "result exists" 70 "exists already"
ln -s "$T/elsewhere" "$T/link"; run result t "$T/link"; expect "result is a dangling link" 70 "exists already"
check "dangling link not followed" [ ! -e "$T/elsewhere" ]
ln -s "$T/tasks/t/tmp" "$T/into"; mkdir "$T/away"; ln -s "$T/away" "$T/tasks/t/out"
# The caller's own links, on through the agent's link.
ln -s "$T/tasks/t" "$T/viatask"; ln -s tasks/t/out "$T/viaout"
for path in "$T/tasks/t/r" "$T/tasks/r" "$T/into/r" "$T/tasks/t/out/r" "$T/viatask/out/r" "$T/viaout/r"; do
  run result t "$path"; expect "result inside the tasks: ${path#"$T/"}" 70 "is inside $T/tasks"
  check "nothing written: ${path#"$T/"}" [ ! -e "$path" ]
done
# $(...) drops a newline at the end of a name or link target, which would lose the way.
mkdir "$T/w"$'\n'; ln -s "$T/tasks/t/out" "$T/w"$'\n/in'; ln -s in "$T/w"$'\n/rel'; ln -s "$T/tasks/t/out" "$T/b"$'\n'; ln -s $'b\n' "$T/lb"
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

# The workspace: several projects in one lasting task.
work() { git -C "$S/repo" -c user.name=t -c user.email=t@example.com "$@"; }
work branch -q -f next "$base"; work checkout -q next; echo new >"$S/repo/file"; work add file; work commit -q -m next
next=$(work rev-parse next); work checkout -q -; work bundle create -q "$S/next.bundle" next
W() { echo "$T/tasks/workspace/$1"; }
setup; run new workspace/one "$S/in.bundle" "$base"; expect "first project" 0 "tasks/workspace/s/one"
run new workspace/two "$S/in.bundle" "$base"; expect "second project" 0 "tasks/workspace/s/two"
check "project on its branch" [ "$(git -C "$(W s/one)" symbolic-ref --short HEAD)" = agent/one ]
check "project without a remote" [ -z "$(git -C "$(W s/one)" remote)" ]
run new workspace/one "$S/in.bundle" "$base"; expect "project exists" 70 "exists already"
run new workspace/three "$S/in.bundle" "${base//[0-9]/a}"; expect "project: commit not in the bundle" 70 "no clone of"
check "a failed project leaves nothing" [ "$(ls "$(W s)" | tr '\n' ' ')$(ls "$(W ro)" | tr '\n' ' ')" = "one two one.commit two.commit " ]
mkdir "$(W s/five)"; run new workspace/five "$S/in.bundle" "$base"; expect "project: the agent made that folder" 70 "no clone of"
check "the agent's folder and the other projects are kept" [ "$(ls "$(W s)" | tr '\n' ' ')" = "five one two " ]
run new workspace "$S/in.bundle" "$base"; expect "workspace is no plain task" 70 "is for projects"
run exec workspace -- jq x; expect "workspace needs a project" 70 "is for projects"
for name in workspace/ workspace/.. workspace/a/b workspace/A t/one /one; do run new "$name" "$S/in.bundle" "$base"; expect "bad project '$name'" 70 "is not \[a-z0-9-\]+"; done
run exec workspace/none -- jq x; expect "unknown project" 70 "no task 'workspace/none'"
run exec workspace/one -- jq x; expect "exec in a project" 0 "jq x"
check "exec: in the project" grep -qx "PWD=$(W s/one)" "$T/env-jq"

run refresh workspace/one "$S/next.bundle" "$next"; expect "refresh" 0
check "refresh: new commit" [ "$(git -C "$(W s/one)" rev-parse HEAD)" = "$next" ]
check "refresh: new base" [ "$(cat "$(W ro/one.commit)")" = "$next" ]
check "refresh: no bundle left" [ "$(ls "$(W ro)" | tr '\n' ' ')" = "one.commit two.commit " ]
git -C "$(W s/two)" commit -q --allow-empty -m mine
run refresh workspace/two "$S/next.bundle" "$next"; expect "refresh keeps the agent's commits" 0
run result workspace/two "$T/two"; expect "result of a project" 0
git -C "$S/repo" fetch -q "$T/two" agent/two
check "result: the agent's commit and the merge" [ "$(git -C "$S/repo" log --format=%s "$next..FETCH_HEAD" | grep -c mine)" = 1 ]
run refresh workspace/two "$S/in.bundle" "${base//[0-9]/a}"; expect "refresh: commit not in the bundle" 70 "not refreshed"
run new workspace/four "$S/in.bundle" "$base"; echo other >"$(W s/four)/file"
run refresh workspace/four "$S/next.bundle" "$next"; expect "refresh: uncommitted work" 70 "not refreshed"
check "uncommitted work is kept" [ "$(cat "$(W s/four)/file")" = other ]
git -C "$(W s/four)" add file; git -C "$(W s/four)" commit -q -m other
run refresh workspace/four "$S/next.bundle" "$next"; expect "refresh: conflict" 70 "not refreshed"
check "conflict: undone" [ -z "$(git -C "$(W s/four)" status --porcelain)" ]
check "conflict: old base" [ "$(cat "$(W ro/four.commit)")" = "$base" ]
git -C "$(W s/one)" checkout -q -b aside; run refresh workspace/one "$S/next.bundle" "$next"; expect "refresh: another branch is out" 70 "not on agent/one" "not refreshed"

# Tasks: worktrees beside the main checkout.
main_ref() { git -C "$(W s/one)" rev-parse refs/remotes/origin/main; }
add_task() { git -C "$(W s/one)" worktree add -q -b "agent/$1" "$(W "wt/$1")" refs/remotes/origin/main; }
setup; run new workspace/one "$S/in.bundle" "$base"
check "project: origin/main" [ "$(main_ref)" = "$base" ]
add_task idle; add_task busy; echo draft >"$(W wt/busy)/file"; echo kept >"$(W wt/busy)/untracked"; git -C "$(W wt/busy)" add file
add_task done; git -C "$(W wt/done)" commit -q --allow-empty -m "task work"
tasks() { git -C "$(W s/one)" for-each-ref refs/heads/agent/idle refs/heads/agent/busy refs/heads/agent/done; git -C "$(W wt/busy)" status --porcelain; cat "$(W wt/busy)/file" "$(W wt/busy)/untracked"; }
before=$(tasks)
run refresh workspace/one "$S/next.bundle" "$next"; expect "refresh beside tasks" 0
check "refresh: origin/main" [ "$(main_ref)" = "$next" ]
check "refresh: tasks are untouched" [ "$(tasks)" = "$before" ]
run result workspace/one done "$T/slug"; expect "result of a task" 0
git -C "$S/repo" fetch -q "$T/slug" agent/done
check "result of a task: only its commit" [ "$(git -C "$S/repo" log --format=%s "$next..FETCH_HEAD")" = "task work" ]
run result workspace/one idle "$T/none"; expect "result of a task without a commit" 70 "is there a commit on agent/idle"
run result workspace/one nope "$T/none"; expect "result of an unknown task" 70 "is there a commit on agent/nope"
check "no file left" [ ! -e "$T/none" ]
for slug in Bad ../x a/b --all ""; do run result workspace/one "$slug" "$T/none"; expect "bad slug '$slug'" 70 "is not a task's name"; done
run result t done "$T/none"; expect "slug of a plain task" 70 "only a project has tasks"
echo other >"$(W s/one)/file"; git -C "$(W s/one)" commit -q -a -m other; git -C "$S/repo" checkout -q next; echo newer >"$S/repo/file"; work commit -q -a -m newer
work bundle create -q "$S/newer.bundle" next; newer=$(work rev-parse next); work reset -q --hard "$next"; work checkout -q -
run refresh workspace/one "$S/newer.bundle" "$newer"; expect "refresh: conflict beside tasks" 70 "not refreshed"
check "conflict: old origin/main" [ "$(main_ref)" = "$next" ]
git -C "$(W s/one)" update-ref -d refs/remotes/origin/main
run refresh workspace/one "$S/next.bundle" "$next"; expect "refresh of a project from before the tasks" 0
check "it has origin/main now" [ "$(main_ref)" = "$next" ]
setup; run refresh t "$S/next.bundle" "$next"; expect "refresh of a plain task" 0
check "plain task: new base" [ "$(cat "$T/tasks/t/ro/commit")" = "$next" ]

ready() { setup; touch "$T/loaded"; echo hush-hush >"$T/password"; chmod 440 "$T/password"; }
ready; run serve; expect "serve" 0 "opencode serve --stdio --hostname 127.0.0.1 --port 47110" "!hush-hush"
check "serve: password in the environment" grep -qx OPENCODE_PASSWORD=hush-hush "$T/env-opencode"
check "serve: read-only config, none from clones" [ "$(grep -cxE "OPENCODE_CONFIG_DIR=/nix/store/opencode|OPENCODE_CONFIG_PROJECT_DISABLE=1|OPENCODE_DISABLE_[A-Z_]+=1" "$T/env-opencode")" = 6 ]
check "serve: no file watcher" grep -qx OPENCODE_DISABLE_FILEWATCHER=1 "$T/env-opencode"
check "serve: in the workspace" grep -qx "PWD=$(W s)" "$T/env-opencode"
check "serve: only the password reached one tool" [ "$(grep -l hush-hush "$T"/env-* "$T/calls" "$T/out")" = "$T/env-opencode" ]
check "serve: stdin does not end" [ "$(cat "$T/stdin")" -gt 128 ]
mkdir -p "$(W home/.agents/skills)"; run serve; expect "serve again" 0 "opencode serve"
check "serve: no skills from earlier runs" [ ! -e "$(W home/.agents)" ]
ready; run serve; rmdir "$(W s)"; run serve; expect "serve: the agent removed the project folder" 0 "opencode serve"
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
check "serve: the shells read nothing of the agent's" grep -qx "HOME=$(W ro)" "$T/env-zsh"
ready; echo "if shopt -q login_shell; then PATH=/usr/bin:/bin; fi" >"$T/login-env"; refuses "tools lost in a login bash" "bash -lc does not find task-new"
ready; OPENCODE_CONFIG="" refuses "not switched on" "not switched on"
ready; run serve x; expect "serve takes nothing" 70 "usage:"

touch "$T/tasks/t/s/bun.lock"
rm "$T/sandbox-exec"
for args in "new u $S/in.bundle $base" "exec t -- jq x" "install t" "vibe t $S/prompt" "result t $T/r2"; do
  read -ra words <<<"$args"
  run "${words[@]}"; expect "no sandbox-exec: $args" 70 "sandbox-exec is missing" "!jq x"
done

probe() { # probe <name> <line for $F/broken> <pattern>: every command that probes stops
  setup; echo "$2" >"$T/broken"; touch "$T/tasks/t/s/bun.lock"
  for args in "exec t -- jq x" "install t" "vibe t $S/prompt" "result t $T/r" "refresh t $S/next.bundle $next" "new workspace/one $S/in.bundle $base"; do
    read -ra words <<<"$args"
    run "${words[@]}"; expect "$1: $args" 70 "$3" "nothing started" "!jq x" "!bun install" "!vibe -p"
  done
  check "$1: nothing cloned or merged" [ "$(cat "$T/tasks/t/ro/commit") $(ls "$T/tasks/workspace/s")" = "$base " ]
}
probe "home readable" "ls /Users/agent 0" "OPEN: read the agent's home"
probe "tool missing" "bun --version 1 broken" "does not work: bun: broken"
one() { setup; echo "$2" >"$T/broken"; run exec t -- jq x; expect "$1" 70 "$3" "nothing started" "!jq x"; }
one "ro writable" "touch /ro/ 0" "OPEN: write in .*/ro"
one "config replaceable" "ln config.toml 0" "OPEN: replace Vibe's config"
one "Vibe's .env writable" "touch vibe/.env 0" "OPEN: write Vibe's .env"
one "internet open" "nc 1.1.1.1 0" "OPEN: internet"
one "dead address is no proof" "nc 1.1.1.1 1 Connection refused" "internet: failed, but not refused: Connection refused"
one "missing file is no proof" "ls /etc/agent-account 1 No such file or directory" "failed, but not refused"
one "Ollama open" "nc 11434 0" "OPEN: local Ollama"
setup; export launch="$T/bin/jq"; run exec t -- rg x; unset launch; expect "a command in the caller's environment is not run" 0 "rg x" "!jq /usr/bin/env"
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
setup; chmod 500 "$T/tasks/t"; run exec t -- jq x; expect "task closed its own directory" 70 "does not work: make a directory in the task directory" "does not work: move a directory out of the task directory" "!jq x"
chmod 700 "$T/tasks/t"; run exec t -- jq x; expect "task directory open again" 0 "jq x"
check "probes leave nothing" [ "$(ls "$T/tasks/t" | tr '\n' ' ')" = "home ro s tmp vibe " ]
setup; printf '#!/bin/sh\nexit 0\n' >"$T/sandbox-exec"; run exec t -- jq x; expect "sandbox-exec that runs nothing" 70 "did not finish"

echo "$cases cases, $fails failed"
[ "$fails" = 0 ]
