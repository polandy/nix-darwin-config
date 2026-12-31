# `agent-run`: starts a coding agent in the sandbox, as the agent's account (docs/user/ammi.md). Its own refusals exit 70; Vibe uses 0 to 3.
umask 077
LC_ALL=C

die() { echo "agent-run: $1" >&2; exit 70; }
usage() {
  cat >&2 <<'TEXT'
usage: agent-run new <task> <bundle> <commit>
       agent-run install <task>
       agent-run exec <task> -- <command>...
       agent-run vibe [--model <alias>] [--max-turns <n>] [--max-tokens <n>] [--time-limit <seconds>] <task> <prompt file>
       agent-run result <task> <file>
TEXT
  exit 70
}

# sandbox [<name>=<value>...] -- <command>...: in the clone. The caller must not enter it: the agent can replace it.
sandbox() {
  local vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  [ -z "$BROWSERS" ] || vars+=("PLAYWRIGHT_BROWSERS_PATH=$BROWSERS")
  # --norc: with a socket as stdin, bash -c reads the task's ~/.bashrc.
  # shellcheck disable=SC2016 # expands inside
  /usr/bin/env -i HOME="$T/home" TMPDIR="$T/tmp" VIBE_HOME="$T/vibe" LANG=en_US.UTF-8 PATH="$BOX_PATH" "${vars[@]}" \
    "$SANDBOX_EXEC" -D "T=$T" -f "$PROFILE" /bin/bash --norc -c 'cd "$0" && exec "$@"' "$T/s" "$@"
}

task() { # task <name>
  [[ $1 =~ ^[a-z0-9-]+$ ]] || die "task name '$1' is not [a-z0-9-]+"
  T=$TASKS/$1
  branch=agent/$1
}

existing() { # existing <name>
  task "$1"
  [ -s "$T/ro/commit" ] || die "no task '$1'"
}

through_tasks() { # through_tasks <absolute path>: does the way there, link by link, enter $TASKS? By inode, so that no other spelling passes
  local at=/ rest=$1/ part link hops=0
  while [ -n "$rest" ]; do
    part=${rest%%/*} rest=${rest#*/}
    case $part in
    "" | .) continue ;;
    ..) at=$(dirname "$at"); continue ;;
    esac
    at=${at%/}/$part
    [ ! "$at" -ef "$TASKS" ] || return 0
    [ -L "$at" ] || continue
    hops=$((hops + 1))
    [ "$hops" -le 40 ] || return 0
    # The dot keeps a newline at the end of the target, which $(...) drops: the walk would go elsewhere.
    link=$(readlink "$at"; echo .)
    link=${link%$'\n.'}
    [[ $link != *$'\n'* ]] || return 0
    rest=$link/$rest
    if [[ $link = /* ]]; then at=/; else at=$(dirname "$at"); fi
  done
  return 1
}

probe() {
  local said
  said=$(sandbox T="$T" AGENT_HOME="$AGENT_HOME" PRIMARY_HOME="$PRIMARY_HOME" PROXY_PORT="$PROXY_PORT" NIX="$(readlink -f "$NIX")" -- /bin/bash "$PROBES" </dev/null) || die "the sandbox does not hold, nothing started"
  [ "$said" = "probes passed" ] || die "the probes did not finish, nothing started"
}

[ "$(id -un)" = "$AGENT" ] || die "run it as $AGENT"
[ -x "$SANDBOX_EXEC" ] || die "$SANDBOX_EXEC is missing"
[ $# -ge 2 ] || usage
cd /
ulimit -n 8192
command=$1
shift

case $command in
new)
  [ $# = 3 ] || usage
  task "$1"
  [[ $2 = /* ]] || die "the bundle needs an absolute path"
  [ -f "$2" ] && [ -r "$2" ] || die "no readable bundle $2"
  [[ $3 =~ ^[0-9a-f]{40}$ ]] || die "'$3' is not a full commit hash"
  mkdir -p "$TASKS"
  mkdir "$T" 2>/dev/null || die "task '$1' exists already, or $TASKS is not writable"
  trap 'rm -rf "$T"' EXIT
  mkdir "$T/s" "$T/ro" "$T/home" "$T/tmp" "$T/vibe"
  cp "$2" "$T/ro/bundle"
  # shellcheck disable=SC2016 # expands inside
  sandbox -- /bin/bash --norc -ec '
    git clone -q --no-checkout "$1" .
    git remote remove origin
    git config user.name agent
    git config user.email agent@localhost
    git checkout -q -b "$2" "$3"' new "$T/ro/bundle" "$branch" "$3" || die "no clone of $3 from the bundle"
  rm "$T/ro/bundle"
  echo "$3" >"$T/ro/commit"
  trap - EXIT
  echo "$T"
  ;;
install)
  [ $# = 1 ] || usage
  existing "$1"
  probe
  # shellcheck disable=SC2016 # expands inside
  sandbox HTTPS_PROXY="http://127.0.0.1:$PROXY_PORT" -- /bin/bash --norc -c '
    [ -f bun.lock ] || [ -f bun.lockb ] || { echo "agent-run: no bun lock file" >&2; exit 70; }
    exec bun install --frozen-lockfile --ignore-scripts'
  ;;
exec)
  [ $# -ge 3 ] && [ "$2" = -- ] || usage
  existing "$1"
  shift 2
  probe
  sandbox -- "$@"
  ;;
vibe)
  model=$DEFAULT_MODEL turns=150 tokens=10000000 seconds=3600
  while [[ ${1-} = --* ]]; do
    [ $# -ge 2 ] || usage
    case $1 in
    --model) model=$2 ;;
    --max-turns) turns=$2 ;;
    --max-tokens) tokens=$2 ;;
    --time-limit) seconds=$2 ;;
    *) usage ;;
    esac
    shift 2
  done
  [ $# = 2 ] || usage
  for n in "$turns" "$tokens" "$seconds"; do [[ $n =~ ^[1-9][0-9]*$ ]] || die "limit '$n' is not a positive number"; done
  existing "$1"
  [[ $2 = /* ]] || die "the prompt file needs an absolute path"
  [ -s "$2" ] && [ -r "$2" ] || die "no readable prompt in $2"
  probe
  sandbox -- curl -q -fsS -o /dev/null --noproxy '*' --max-time 15 "$MODEL_URL/models" || die "the model forward does not answer"
  # Emptied: settings, trust, hooks and agents that an earlier run left there would count too. The profile keeps "vibe" from being a link.
  # Vibe leaves read-only folders; inside, and one by one, so that each opens before find enters it.
  sandbox -- find "$T/vibe" -mindepth 1 -type d ! -perm -700 -exec chmod u+rwx {} \; || die "$T/vibe cannot be emptied"
  rm -rf "$T/vibe" || die "$T/vibe cannot be emptied"
  mkdir "$T/vibe" || die "$T/vibe cannot be created"
  # Vibe's skills; inside, because the agent can make its home a link.
  sandbox -- rm -rf "$T/home/.agents" || die "$T/home/.agents cannot be removed"
  ln -s "$CONFIG" "$T/vibe/config.toml"
  out=$T/out/$(date +%Y%m%d-%H%M%S)
  echo "agent-run: output in $out" >&2
  sandbox -- vibe -p --approval-policy auto-approve --model "$model" --max-turns "$turns" --max-tokens "$tokens" --time-limit "$seconds" --output-dir "$out" <"$2"
  ;;
result)
  [ $# = 2 ] || usage
  existing "$1"
  [[ $2 = /* && $2 != *$'\n'* ]] || die "the result needs an absolute path without a newline"
  parent=$(realpath -e "$(dirname "$2")") || die "no directory for $2"
  # The agent could swap a file or folder in there for a link; a way that stays outside has nothing it can change.
  ! through_tasks "$(dirname "$2")" || die "$2 is inside $TASKS, or leads through it"
  file=$parent/$(basename "$2")
  [ ! -e "$file" ] && [ ! -L "$file" ] || die "$file exists already"
  probe
  set -C
  exec 3>"$file" || die "$file exists already, or cannot be created"
  sandbox -- git bundle create -q - "$(cat "$T/ro/commit")..refs/heads/$branch" >&3 3>&- || { rm -f "$file"; die "no bundle: is there a commit on $branch?"; }
  ;;
*) usage ;;
esac
