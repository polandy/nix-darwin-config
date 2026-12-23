# `worker-check`: is this Mac ready for a coding worker (docs/user/ammi.md)? Changes nothing; expected values come from my.workerHost via runtimeEnv.

if [ $# -gt 0 ]; then
  echo "usage: worker-check" >&2
  exit 2
fi

: "${LOGIN_SHELL:=$SHELL}"
failed=0
pass() { printf '  \033[32mok\033[0m    %s\n' "$1"; }
fail() { # fail <what> <missing step>
  printf '  \033[31mFAIL\033[0m  %s\n' "$1"
  printf '        -> %s\n' "$2"
  failed=1
}

# What `ssh host <command>` gets: the login shell, non-interactive, without this shell's environment.
in_login_shell() {
  env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$LOGIN_SHELL" -c "$1" 2>/dev/null || true
}

read -ra wanted <<<"$TOOLS"
missing=()
for tool in "${wanted[@]}"; do
  [ -n "$(in_login_shell "command -v $tool")" ] || missing+=("$tool")
done
found=$(in_login_shell "command -v claude")
if [ "${#missing[@]}" -gt 0 ]; then
  fail "not on the PATH of a non-interactive shell: ${missing[*]}" "just switch; then cd ~ && mise install"
elif [ "$found" != "$WORKER_CLAUDE" ]; then
  fail "claude is $found, not the low-priority wrapper $WORKER_CLAUDE" "just switch"
else
  pass "PATH of a non-interactive shell has ${wanted[*]}"
fi

read -ra limits <<<"$EXPECT_ENV"
wrong=()
for limit in "${limits[@]}"; do
  [ "$(in_login_shell "printenv ${limit%%=*}")" = "${limit#*=}" ] || wrong+=("$limit")
done
if [ "${#wrong[@]}" -gt 0 ]; then
  fail "limits not set: ${wrong[*]}" "just switch"
else
  pass "limits set: ${limits[*]}"
fi

if ! uninstalled=$(cd "$HOME" && mise ls --missing --no-header 2>/dev/null); then
  fail "mise does not run" "cd ~ && mise ls --missing"
elif [ -n "$uninstalled" ]; then
  fail "toolchains not installed: $(awk '{ printf "%s%s %s", sep, $1, $2; sep = ", " }' <<<"$uninstalled")" "cd ~ && mise install"
else
  pass "toolchains installed"
fi

if [ -d "$HOME/dev/worktrees" ]; then
  pass "$HOME/dev and $HOME/dev/worktrees exist"
else
  fail "$HOME/dev/worktrees missing" "just switch"
fi

guard=$(jq -r '[.hooks.PreToolUse[]?.hooks[]?.command | select(endswith("/claude-guard-bash"))][0] // empty' "$HOME/.claude/settings.json" 2>/dev/null || true)
if [ ! -e "$HOME/.claude/CLAUDE.md" ]; then
  fail "$HOME/.claude/CLAUDE.md missing" "just switch"
elif [ ! -x "$guard" ]; then
  fail "guard hook not active in $HOME/.claude/settings.json" "just switch"
else
  pass "global CLAUDE.md and guard hook in place"
fi

# What a worker gets: hc runs it with the core's environment, which outlives a switch. Logins, keys and agents of this shell prove nothing.
in_hc() {
  hc exec --timeout 20 --cwd "$HOME" "$@" 2>&1 </dev/null
}
fresh="hc server restart --fresh, in an SSH login outside herdr"

if ! in_hc true >/dev/null; then
  fail "hc runs no program here; logins and signing not checked" "hc server status"
else
  started=$(in_hc sh -c 'command -v claude || true')
  wrong=()
  for limit in "${limits[@]}"; do
    [ "$(in_hc printenv "${limit%%=*}" || true)" = "${limit#*=}" ] || wrong+=("$limit")
  done
  if [ "$started" != "$WORKER_CLAUDE" ]; then
    fail "hc starts ${started:-no claude}, not $WORKER_CLAUDE" "$fresh"
  elif [ "${#wrong[@]}" -gt 0 ]; then
    fail "hc starts programs without ${wrong[*]}" "$fresh"
  else
    pass "hc starts $started with the limits"
  fi

  if in_hc "$CLAUDE" auth status >/dev/null; then
    pass "claude is logged in"
  else
    fail "claude is not logged in" "claude auth login"
  fi

  if in_hc gh auth status >/dev/null; then
    pass "gh is logged in"
  else
    fail "gh is not logged in, or its token is invalid" "gh auth login"
  fi

  name=$(in_hc git config --get user.name || true)
  email=$(in_hc git config --get user.email || true)
  key=$(in_hc git config --get user.signingkey || true)
  # shellcheck disable=SC2016 # expands in the inner shell
  if [ -z "$name" ] || [ -z "$email" ]; then
    fail "git identity missing (user.name, user.email)" "just switch"
  elif [ "$(in_hc git config --get commit.gpgsign || true)" != true ]; then
    fail "commit signing is off" "just switch"
  elif [ ! -e "$key" ]; then
    fail "signing key ${key:-(none)} missing" "ssh-keygen -t ed25519, add it to GitHub, update hosts/ammi/home.nix"
  elif ! in_hc env SSH_ASKPASS=/usr/bin/false SSH_ASKPASS_REQUIRE=force sh -c 'echo test | "$1" -Y sign -n git -f "$2"' _ "$SSH_KEYGEN" "$key" >/dev/null; then
    fail "a worker cannot sign with $key: it needs a passphrase" "ssh-add ${key%.pub}, then $fresh, with that agent"
  else
    pass "commits can be signed as $name"
  fi

  github=$(in_hc "$SSH" -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com || true)
  if [[ $github == *"successfully authenticated"* ]]; then
    pass "GitHub accepts the SSH key"
  else
    fail "GitHub over SSH: ${github##*$'\n'}" "ssh -T git@github.com"
  fi
fi

# Sessions, without the processes claude starts under its own name.
sessions=$("$PS" -axo pid=,ppid=,comm= | awk '
  { name = $3; sub(/.*\//, "", name) }
  name == "claude" { parent[$1] = $2 }
  END { for (pid in parent) if (!(parent[pid] in parent)) n++; print n + 0 }')
case "$sessions" in
  0) pass "0 claude sessions running" ;;
  1) pass "1 claude session running" ;;
  *) fail "$sessions claude sessions running, the memory is planned for one" "end the others: hc ls" ;;
esac

exit "$failed"
