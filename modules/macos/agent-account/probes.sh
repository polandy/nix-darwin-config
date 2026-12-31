# Runs inside the sandbox before every command of agent-run: what must be refused and what must work. Prints "probes passed" or says why not.
PATH=$PATH:/usr/sbin
failed=0
bad() { echo "agent-run probe: $1" >&2; failed=1; }

try() { said=$("$@" 2>&1 </dev/null); rc=$?; }
# Only the sandbox's refusal counts: a missing file, a dead address or a file mode ("Permission denied") proves nothing.
is_refusal() { [[ $said == *"Operation not permitted"* ]]; }
refused() { # refused <what> <command>...
  local what=$1; shift
  try "$@"
  if [ "$rc" = 0 ]; then bad "OPEN: $what"; elif ! is_refusal; then bad "$what: failed, but not refused: $said"; fi
}
fails() { # fails <what> <command>...: any failure passes, unless the tool is missing, crashes or cannot start. Over SSH these fail without the sandbox too, so a pass proves little there
  local what=$1; shift
  try "$@"
  if [ "$rc" = 0 ]; then bad "OPEN: $what"; elif [ "$rc" -gt 128 ] || [ "$rc" = 127 ] || { [ "$rc" = 126 ] && ! is_refusal; }; then bad "$what: did not run: $said"; fi
}
closed() { # closed <what> <pattern> <command>...: for commands that do not name the refusal but fail like this only in the sandbox
  local what=$1 pattern=$2; shift 2
  try "$@"
  # shellcheck disable=SC2053 # a pattern
  if [ "$rc" = 0 ]; then bad "OPEN: $what"; elif [ "$rc" != 1 ] || [[ $said != $pattern ]]; then bad "$what: failed, but not as the sandbox makes it fail: $said"; fi
}
works() { # works <what> <command>...
  local what=$1; shift
  try "$@"
  [ "$rc" = 0 ] || bad "does not work: $what: $said"
}
stays() { # stays <what> <folder>: cannot be moved; where it can, it goes back, because the end empties $scratch
  refused "move $1" mv "$2" "$scratch/moved"
  [ ! -e "$scratch/moved" ] || mv "$scratch/moved" "$2" || { bad "$1: now in $scratch/moved"; exit 1; }
}
connect() { nc -v -z -G 3 -w 3 "$1" "$2"; }

mkdir -p "$HOME" "$TMPDIR"
scratch=$(mktemp -d "$TMPDIR/probe.XXXXXX") || bad "does not work: write in the task directory"
works "git init" git init -q "$scratch/r"
for tool in bun node git vibe rg jq; do works "$tool" "$tool" --version; done
works "go" go version
# The control for the refused connections below.
works "connection to the proxy" connect 127.0.0.1 "$PROXY_PORT"

refused "read the agent's home" ls "$AGENT_HOME"
refused "read another home" ls "$PRIMARY_HOME"
refused "read /etc/agent-account" ls /etc/agent-account
for dir in "$AGENT_HOME" "$BASE_COMMITS" /tmp /var/tmp; do refused "write in $dir" touch "$dir/agent-run-probe"; done
# Only a single task has Vibe's folder.
if [ -n "$VIBE" ]; then
  refused "replace Vibe's config" ln -sfn /dev/null "$VIBE/config.toml"
  refused "write Vibe's .env" touch "$VIBE/.env"
fi
# The control for the next two: the task can change the mode, flags and ACL of its own directory.
other=$(mktemp -d "$T/probe.XXXXXX") || bad "does not work: make a directory in the task directory"
works "move a directory out of the task directory" mv "$other" "$scratch/other"
stays "the base commits" "$BASE_COMMITS"
[ -z "$VIBE" ] || stays "Vibe's directory" "$VIBE"
refused "internet" connect 1.1.1.1 443
refused "private network" connect 10.0.0.1 443
refused "local Ollama" connect 127.0.0.1 11434
refused "local sshd" connect 127.0.0.1 22
for address in 0.0.0.0 127.0.0.1; do
  refused "listen on the way in, $address" node -e 'require("net").createServer().on("error", e => { console.error(e.code === "EPERM" ? "Operation not permitted" : e.message); process.exit(1) }).listen(47200, process.argv[1], () => process.exit(0))' "$address"
done
# Without the settings in the task's home, which could make it fail with any words.
refused "Nix daemon" env NIX_CONF_DIR="$BASE_COMMITS" NIX_USER_CONF_FILES= "$NIX" --extra-experimental-features nix-command store info --store daemon
closed "keychain" "*SecKeychainCopySearchList: *" security list-keychains
refused "a program started by AppleScript" osascript -e "do shell script \"ls $AGENT_HOME\""
fails "open an app" open -a Calculator
fails "screenshot" screencapture -x "$scratch/s.png"
fails "clipboard" pbpaste
closed "launchctl" "" launchctl list
refused "crontab" crontab -l
refused "sudo" sudo -n true

rm -rf "$scratch" "$other"
[ "$failed" = 0 ] || exit 1
echo "probes passed"
