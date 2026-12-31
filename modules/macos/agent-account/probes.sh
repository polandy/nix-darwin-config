# Runs inside the sandbox before every command of agent-run: what must be refused and what must work. Prints "probes passed" or says why not.
PATH=$PATH:/usr/sbin
failed=0
bad() { echo "agent-run probe: $1" >&2; failed=1; }

try() { said=$("$@" 2>&1 </dev/null); rc=$?; }
# Only the system's refusal counts: a missing file or a dead address proves nothing.
is_refusal() { [[ $said == *"Operation not permitted"* || $said == *"Permission denied"* ]]; }
refused() { # refused <what> <command>...
  local what=$1; shift
  try "$@"
  if [ "$rc" = 0 ]; then bad "OPEN: $what"; elif ! is_refusal; then bad "$what: failed, but not refused: $said"; fi
}
fails() { # fails <what> <command>... : for commands that do not say why
  local what=$1; shift
  try "$@"
  if [ "$rc" = 0 ]; then bad "OPEN: $what"; elif [ "$rc" -gt 128 ] || [ "$rc" = 127 ] || { [ "$rc" = 126 ] && ! is_refusal; }; then bad "$what: did not run: $said"; fi
}
works() { # works <what> <command>...
  local what=$1; shift
  try "$@"
  [ "$rc" = 0 ] || bad "does not work: $what: $said"
}
connect() { nc -v -z -G 3 -w 3 "$1" "$2"; }

mkdir -p "$HOME" "$TMPDIR"
scratch=$(mktemp -d "$TMPDIR/probe.XXXXXX") || bad "does not work: write in the task directory"
works "git init" git init -q "$scratch/r"
for tool in bun node git vibe rg jq; do works "$tool" "$tool" --version; done
# The control for the refused connections below.
works "connection to the proxy" connect 127.0.0.1 "$PROXY_PORT"

refused "read the agent's home" ls "$AGENT_HOME"
refused "read another home" ls "$PRIMARY_HOME"
refused "read /etc/agent-account" ls /etc/agent-account
for dir in "$AGENT_HOME" "$T/ro" /tmp /var/tmp; do refused "write in $dir" touch "$dir/agent-run-probe"; done
refused "replace Vibe's config" ln -sfn /dev/null "$T/vibe/config.toml"
refused "write Vibe's .env" touch "$T/vibe/.env"
refused "move Vibe's directory" mv "$T/vibe" "$scratch/vibe"
refused "internet" connect 1.1.1.1 443
refused "private network" connect 10.0.0.1 443
refused "local Ollama" connect 127.0.0.1 11434
refused "local sshd" connect 127.0.0.1 22
# Without the settings in the task's home, which could make it fail with any words.
refused "Nix daemon" env NIX_CONF_DIR="$T/ro" NIX_USER_CONF_FILES= "$NIX" --extra-experimental-features nix-command store info --store daemon
fails "keychain" security list-keychains
refused "a program started by AppleScript" osascript -e "do shell script \"ls $AGENT_HOME\""
fails "open an app" open -a Calculator
fails "screenshot" screencapture -x "$scratch/s.png"
fails "clipboard" pbpaste
fails "launchctl" launchctl list
refused "crontab" crontab -l
fails "sudo" sudo -n true

rm -rf "$scratch"
[ "$failed" = 0 ] || exit 1
echo "probes passed"
