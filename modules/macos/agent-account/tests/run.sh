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
  "nc "*" 47100" | bun* | node* | rg* | jq* | curl* | "vibe --version") exit 0 ;;
  vibe*) cat >"$F/prompt" ;;
  "mv "*"/vibe "*) echo "mv: Operation not permitted" >&2; exit 1 ;;
  mv*) exec /bin/mv "$@" ;;
  "security list-keychains") echo "security: SecKeychainCopySearchList: One or more parameters passed to a function were not valid." >&2; exit 1 ;;
  nc* | ls* | touch* | ln* | nix* | osascript* | crontab* | sudo*) echo "$tool: Operation not permitted" >&2; exit 1 ;;
  *) exit 1 ;;
esac
FAKE
  chmod +x "$T/sandbox-exec" "$T/bin/tool"
  cp "$T/bin/tool" "$T/bin/nix"
  for tool in nc ls touch ln mv bun node rg jq curl vibe security osascript open screencapture pbpaste launchctl crontab sudo; do ln -s tool "$T/bin/$tool"; done
  : >"$T/broken"
  run new t "$S/in.bundle" "$base"
  : >"$T/calls"
}

run() {
  rc=0
  env AGENT="${WHO-$(id -un)}" AGENT_HOME=/Users/agent PRIMARY_HOME=/Users/andy TASKS="$T/tasks" SANDBOX_EXEC="$T/sandbox-exec" PROFILE=/profile.sb \
    PROBES="$here/../probes.sh" CONFIG=/nix/store/vibe.toml BOX_PATH="$T/bin:$PATH" BROWSERS="${BROWSERS-}" PROXY_PORT=47100 \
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

touch "$T/tasks/t/s/bun.lock"
rm "$T/sandbox-exec"
for args in "new u $S/in.bundle $base" "exec t -- jq x" "install t" "vibe t $S/prompt" "result t $T/r2"; do
  read -ra words <<<"$args"
  run "${words[@]}"; expect "no sandbox-exec: $args" 70 "sandbox-exec is missing" "!jq x"
done

probe() { # probe <name> <line for $F/broken> <pattern>: every command that probes stops
  setup; echo "$2" >"$T/broken"; touch "$T/tasks/t/s/bun.lock"
  for args in "exec t -- jq x" "install t" "vibe t $S/prompt" "result t $T/r"; do
    read -ra words <<<"$args"
    run "${words[@]}"; expect "$1: $args" 70 "$3" "nothing started" "!jq x" "!bun install" "!vibe -p"
  done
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
