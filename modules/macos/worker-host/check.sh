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

warn() { # warn <what> <possible step>
  printf '  \033[33mwarn\033[0m  %s\n' "$1"
  printf '        -> %s\n' "$2"
}

# What `ssh host <command>` gets: the login shell, non-interactive, without this shell's environment.
in_login_shell() {
  env -i HOME="$HOME" USER="$USER" LOGNAME="$USER" PATH=/usr/bin:/bin:/usr/sbin:/sbin "$LOGIN_SHELL" -c "$1" 2>/dev/null || true
}

# In fanind's account: it delivers with fanind's credentials, so a missing gh login, key or Docker is no fault here.
as_fanind=""
login="an SSH login outside herdr"
if [ -n "${FANIND_USER:-}" ] && [ "$(id -un)" = "$FANIND_USER" ]; then
  as_fanind=1
  login="sudo -iu $FANIND_USER"
  pass "checked as account $FANIND_USER, for fanind's workers"
fi
worker_claude="$HOME/$WORKER_CLAUDE"

read -ra wanted <<<"$TOOLS"
missing=()
for tool in "${wanted[@]}"; do
  [ -n "$(in_login_shell "command -v $tool")" ] || missing+=("$tool")
done
found=$(in_login_shell "command -v claude")
if [ "${#missing[@]}" -gt 0 ]; then
  fail "not on the PATH of a non-interactive shell: ${missing[*]}" "just switch; then cd ~ && mise install"
elif [ "$found" != "$worker_claude" ]; then
  fail "claude is $found, not the low-priority wrapper $worker_claude" "just switch"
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
elif [[ $("$guard" 2>/dev/null <<<'{"cwd": "/", "tool_input": {"command": "rm /x"}}' || true) != *'"permissionDecision":"ask"'* ]]; then
  # No ask rule covers rm and mv here.
  fail "guard hook does not ask before rm outside $HOME/dev/worktrees" "just switch"
else
  pass "global CLAUDE.md and guard hook in place"
fi

# Claude Code asks both on the screen, where nobody answers a worker. The file also holds account data: print none of it.
state="$HOME/.claude.json"
if [ "$(jq -r '.hasCompletedOnboarding == true' "$state" 2>/dev/null || true)" = true ]; then
  pass "Claude Code's first-run onboarding is done"
else
  fail "Claude Code's first-run onboarding is not done" "claude, in $login: answer its first questions, then /exit"
fi

# Trust belongs to the repository's main checkout; its worktrees have a .git file and follow it.
trusted=0
untrusted=""
for checkout in "$HOME"/dev/*/; do
  checkout=${checkout%/}
  [ -d "$checkout/.git" ] || continue
  if [ "$(jq -r --arg dir "$checkout" '.projects[$dir].hasTrustDialogAccepted == true' "$state" 2>/dev/null || true)" = true ]; then
    trusted=$((trusted + 1))
  else
    untrusted+="${untrusted:+, }dev/${checkout##*/}"
  fi
done
if [ -n "$untrusted" ]; then
  fail "project checkouts not trusted by Claude Code: $untrusted" "in each: claude, in $login; trust the folder, then /exit"
else
  pass "project checkouts under $HOME/dev trusted: $trusted"
fi

# What a worker gets: hc runs it with the core's environment, which outlives a switch. Logins, keys and agents of this shell prove nothing.
in_hc() {
  hc exec --timeout 20 --cwd "$HOME" "$@" 2>&1 </dev/null
}
fresh="hc server restart --fresh, in $login"
# Any hc command, `server status` too, starts a core when none runs, and that core keeps this shell's environment for later workers: look first.
core_runs() {
  "$PS" -axo uid=,command= | awk -v uid="$(id -u)" '$1 == uid && $2 ~ /(^|\/)(hc|herdr-core)$/ && $3 == "serve" { found = 1 } END { exit !found }'
}

hc_answers=""
if ! core_runs; then
  fail "no hc core runs; logins and signing not checked" "hc ls, in $login: starts one with that login's environment"
elif ! in_hc true >/dev/null; then
  fail "hc runs no program here; logins and signing not checked" "hc server status"
else
  hc_answers=1
  started=$(in_hc sh -c 'command -v claude || true')
  wrong=()
  for limit in "${limits[@]}"; do
    [ "$(in_hc printenv "${limit%%=*}" || true)" = "${limit#*=}" ] || wrong+=("$limit")
  done
  if [ "$started" != "$worker_claude" ]; then
    fail "hc starts ${started:-no claude}, not $worker_claude" "$fresh"
  elif [ "${#wrong[@]}" -gt 0 ]; then
    fail "hc starts programs without ${wrong[*]}" "$fresh"
  else
    pass "hc starts $started with the limits"
  fi

  # The answer, not the exit code: a timeout or a crash is no missing login. Never print it, it names the account.
  status=0
  auth=$(hc exec --timeout 20 --cwd "$HOME" "$CLAUDE" auth status --json 2>/dev/null </dev/null) || status=$?
  case $(jq -r .loggedIn <<<"$auth" 2>/dev/null || true) in
  true) pass "claude is logged in" ;;
  false) fail "claude is not logged in" "claude auth login" ;;
  *) fail "claude auth status gave no answer through hc (exit $status)" "hc exec --cwd ~ $CLAUDE auth status" ;;
  esac

  if [ -n "$as_fanind" ]; then
    : # no gh login here
  elif in_hc gh auth status >/dev/null; then
    pass "gh is logged in"
  else
    fail "gh is not logged in, or its token is invalid" "gh auth login"
  fi

  name=$(in_hc git config --get user.name || true)
  email=$(in_hc git config --get user.email || true)
  key=$(in_hc git config --get user.signingkey || true)
  signs=$(in_hc git config --get commit.gpgsign || true)
  # shellcheck disable=SC2016 # expands in the inner shell
  if [ -z "$name" ] || [ -z "$email" ]; then
    fail "git identity missing (user.name, user.email)" "just switch"
  elif [ -n "$as_fanind" ] && [ "$signs" = true ]; then
    fail "commit signing is on, but this account has no key: commits fail" "git config --show-origin --get commit.gpgsign"
  elif [ -n "$as_fanind" ]; then
    pass "git identity set: $name, unsigned commits"
  elif [ "$signs" != true ]; then
    fail "commit signing is off" "just switch"
  elif [ ! -e "$key" ]; then
    fail "signing key ${key:-(none)} missing" "ssh-keygen -t ed25519, add it to GitHub, update hosts/ammi/home.nix"
  elif ! in_hc env SSH_ASKPASS=/usr/bin/false SSH_ASKPASS_REQUIRE=force sh -c 'echo test | "$1" -Y sign -n git -f "$2"' _ "$SSH_KEYGEN" "$key" >/dev/null; then
    fail "a worker cannot sign with $key: it needs a passphrase" "ssh-add ${key%.pub}, then $fresh, with that agent"
  else
    pass "commits can be signed as $name"
  fi

  if [ -z "$as_fanind" ]; then
    github=$(in_hc "$SSH" -o BatchMode=yes -o ConnectTimeout=10 -T git@github.com || true)
    if [[ $github == *"successfully authenticated"* ]]; then
      pass "GitHub accepts the SSH key"
    else
      fail "GitHub over SSH: ${github##*$'\n'}" "ssh -T git@github.com"
    fi
  fi
fi

if [ -n "$as_fanind" ]; then
  # The VM mounts the main account's ~/dev writable: its socket would open that directory.
  if [ -n "$(in_login_shell 'docker version >/dev/null && echo yes')" ] || { [ -n "$hc_answers" ] && in_hc docker version >/dev/null; }; then
    fail "Docker answers in this account, which must not reach it" "docker context ls; docs/user/ammi.md, Workers from fanind"
  else
    pass "no Docker in this account, on purpose"
  fi

  if [ -x "$HOME/.local/bin/fanin" ]; then
    pass "fanin binary in place"
  else
    fail "$HOME/.local/bin/fanin missing" "docs/user/ammi.md, Workers from fanind"
  fi
# Docker as a worker gets it.
elif [ -n "${DOCKER_SIZE:-}" ]; then
  restart="tail $DOCKER_LOG; sudo launchctl kickstart -k $DOCKER_JOB"
  # Colima lists the VM's size, docker shows that the daemon in it answers.
  running=$(in_login_shell 'docker version >/dev/null && colima list --json' | jq -r 'select(.name == "default" and .status == "Running")
    | "\(.cpus) CPUs, \(.memory / 1073741824) GB memory, \(.disk / 1073741824) GB disk"' 2>/dev/null || true)
  if [ -z "$running" ]; then
    fail "Docker does not answer in a non-interactive shell" "$restart"
  elif [ "$running" != "$DOCKER_SIZE" ]; then
    fail "the Docker VM has $running, not $DOCKER_SIZE" "$restart (a disk only grows)"
  else
    pass "Docker answers, VM with $running"
  fi

  missing=()
  for plugin in compose buildx; do
    [ -n "$(in_login_shell "docker $plugin version")" ] || missing+=("$plugin")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    fail "docker finds no ${missing[*]}" "just switch"
  else
    pass "docker finds compose and buildx"
  fi

  if [ -z "$hc_answers" ]; then
    : # reported above
  elif in_hc docker version >/dev/null; then
    pass "Docker answers through hc"
  else
    fail "Docker does not answer through hc" "$fresh"
  fi
fi

# node_exporter, where the host runs it; the filter's own state needs root, so its loader's marker counts.
if [ -n "${EXPORTER_URL:-}" ]; then
  metrics=$(curl -fsS --max-time 5 "$EXPORTER_URL/metrics" 2>/dev/null || true)
  if [[ $metrics == *node_exporter_build_info* ]]; then
    pass "node_exporter answers on $EXPORTER_URL"
  else
    fail "node_exporter does not answer on $EXPORTER_URL" "sudo launchctl kickstart -k system/org.nixos.prometheus-node-exporter"
  fi

  if [ -z "$(find "$EXPORTER_PF_LOADED" -mmin -10 2>/dev/null)" ]; then
    fail "node_exporter's pf allowlist not loaded in the last 10 minutes" "cat /var/log/node-exporter-pf.log; sudo launchctl kickstart system/org.nixos.node-exporter-pf"
  elif clients=$(cat "$EXPORTER_PF_LOADED") && [ "${clients:-0}" -gt 0 ]; then
    pass "node_exporter's pf allowlist loaded: $clients client entries"
  else
    fail "node_exporter's pf allowlist has no clients: loopback only" "check $EXPORTER_CLIENTS and /var/log/node-exporter-pf.log"
  fi

  if [[ $("$FIREWALL" --getglobalstate 2>/dev/null || true) != *"State = 0"* ]]; then
    warn "the macOS application firewall is not off: it can block node_exporter without a visible prompt" "$FIREWALL --getglobalstate"
  fi
fi

# fanind's account, seen from outside: its home is closed to this shell.
if [ -n "${FANIND_USER:-}" ]; then
  member() { "$DSEDITGROUP" -o checkmember -m "$FANIND_USER" "$1" 2>/dev/null || true; }
  ssh_group=com.apple.access_ssh # exists while Remote Login is limited to chosen accounts
  uid=$(id -u "$FANIND_USER" 2>/dev/null || true)
  if [ -z "$uid" ]; then
    fail "account $FANIND_USER missing" "just switch"
  elif [ "$uid" != "$FANIND_UID" ]; then
    fail "account $FANIND_USER has uid $uid, not $FANIND_UID" "my.workerHost.fanind.uid in hosts/ammi/default.nix"
  elif [[ $(member admin) != no* ]]; then
    fail "account $FANIND_USER is an administrator, or macOS does not say" "sudo dseditgroup -o edit -d $FANIND_USER -t user admin"
  elif "$DSEDITGROUP" -o read "$ssh_group" >/dev/null 2>&1 && [[ $(member "$ssh_group") != yes* ]]; then
    fail "Remote Login does not admit $FANIND_USER" "sudo dseditgroup -o edit -a $FANIND_USER -t user $ssh_group"
  else
    pass "account $FANIND_USER: no administrator, admitted by Remote Login"
  fi

  if [ -n "$("$FANIND_KEYS" 2>/dev/null || true)" ]; then
    pass "fanind's SSH key is bound to the addresses in $FANIND_CLIENTS"
  else
    fail "fanind's SSH key does not work: no valid address in $FANIND_CLIENTS" "docs/user/ammi.md, Workers from fanind"
  fi
fi

# Sessions, without the processes claude starts under its own name; idle ones are normal.
sessions=$("$PS" -axo pid=,ppid=,comm= | awk '
  { name = $3; sub(/.*\//, "", name) }
  name == "claude" { parent[$1] = $2 }
  END { for (pid in parent) if (!(parent[pid] in parent)) n++; print n + 0 }')
if [ "$sessions" -gt "$WARN_SESSIONS" ]; then
  warn "claude sessions open: $sessions, more than $WARN_SESSIONS" "end idle ones: hc ls"
else
  pass "claude sessions open: $sessions (planned: $MAX_WORKERS working)"
fi

exit "$failed"
