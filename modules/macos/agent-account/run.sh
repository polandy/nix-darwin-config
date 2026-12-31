# `agent-run`: starts a coding agent in the sandbox, as the agent's account (docs/user/ammi.md). Its own refusals exit 70; Vibe uses 0 to 3.
umask 077
LC_ALL=C
launch=""

die() { echo "agent-run: $1" >&2; exit 70; }
usage() {
  cat >&2 <<'TEXT'
usage: agent-run new <task> <bundle> <commit>
       agent-run refresh <task> <bundle> <commit>
       agent-run install <task>
       agent-run exec <task> -- <command>...
       agent-run vibe [--model <alias>] [--max-turns <n>] [--max-tokens <n>] [--time-limit <seconds>] <task> <prompt file>
       agent-run result <task> [<slug>] <file>
       agent-run serve
A task is <name>, or workspace/<project> for a project of the OpenCode server. <slug> is one of the project's worktrees.
TEXT
  exit 70
}

# sandbox [<name>=<value>...] -- <command>...: in the clone. The caller must not enter it: the agent can replace it.
sandbox() {
  local vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  [ -z "$BROWSERS" ] || vars+=("PLAYWRIGHT_BROWSERS_PATH=$BROWSERS")
  # The marker keeps nix-darwin's /etc/zshenv and /etc/bashrc from replacing PATH and adding the workers' limits; BASH_ENV undoes path_helper in a login bash.
  # --norc: with a socket as stdin, bash -c reads the task's ~/.bashrc.
  # shellcheck disable=SC2016 # expands inside
  ${launch:+"$launch"} /usr/bin/env -i HOME="$T/home" TMPDIR="$T/tmp" VIBE_HOME="$T/vibe" LANG=en_US.UTF-8 PATH="$BOX_PATH" __NIX_DARWIN_SET_ENVIRONMENT_DONE=1 BASH_ENV="$LOGIN_ENV" "${vars[@]}" \
    "$SANDBOX_EXEC" -D "T=$T" -f "$PROFILE" /bin/bash --norc -c 'cd "$0" && exec "$@"' "$D" "$@"
}

task() { # task <name>: T its directory, D the clone, base the file with the commit it started from
  [[ $1 =~ ^(workspace/)?[a-z0-9-]+$ ]] || die "task name '$1' is not [a-z0-9-]+"
  [ "$1" != workspace ] || die "workspace is for projects: workspace/<project>"
  project=""
  T=$TASKS/$1 D=$TASKS/$1/s base=$TASKS/$1/ro/commit branch=agent/${1#*/}
  if [[ $1 = */* ]]; then
    project=${1#*/}
    T=$TASKS/workspace
    D=$T/s/$project base=$T/ro/$project.commit
  fi
}

existing() { # existing <name>
  task "$1"
  [ -s "$base" ] || die "no task '$1'"
}

workspace() { # the lasting task of the server; every time, because the agent can remove all but ro
  T=$TASKS/workspace D=$TASKS/workspace/s
  mkdir -p "$T/s" "$T/home" "$T/tmp" "$T/vibe" "$T/ro" || die "$T cannot be set up"
}

given() { # given <bundle> <commit>
  [[ $1 = /* ]] || die "the bundle needs an absolute path"
  [ -f "$1" ] && [ -r "$1" ] || die "no readable bundle $1"
  [[ $2 =~ ^[0-9a-f]{40}$ ]] || die "'$2' is not a full commit hash"
}

take_in() { # take_in <bundle>: a copy that the sandbox can read, but not change
  bundle=$(mktemp "$T/ro/bundle.XXXXXX")
  trap 'rm -f "$bundle"' EXIT
  cp "$1" "$bundle"
}

started_from() { echo "$1" >"$base.new" && mv "$base.new" "$base"; }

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
[ $# -ge 1 ] || usage
cd /
ulimit -n 8192
command=$1
shift

case $command in
new)
  [ $# = 3 ] || usage
  task "$1"
  given "$2" "$3"
  mkdir -p "$TASKS"
  made=$T
  if [ -n "$project" ]; then
    [ ! -e "$base" ] || die "project '$project' exists already"
    made=$D
    workspace
    probe
    take_in "$2"
  else
    mkdir "$T" 2>/dev/null || die "task '$1' exists already, or $TASKS is not writable"
    trap 'rm -rf "$T"' EXIT
    mkdir "$T/s" "$T/ro" "$T/home" "$T/tmp" "$T/vibe"
    bundle=$T/ro/bundle
    cp "$2" "$bundle"
  fi
  # The agent may be at work in the workspace: only the sandbox touches it, and removes only what this call made.
  # shellcheck disable=SC2016 # expands inside
  sandbox -- /bin/bash --norc -ec '
    if [ -n "$4" ]; then
      dir=$PWD/$4
      mkdir "$dir"
      trap "rm -rf \"\$dir\"" EXIT
      cd "$dir"
    fi
    git clone -q --no-checkout "$1" .
    git remote remove origin
    git config user.name agent
    git config user.email agent@localhost
    git checkout -q -b "$2" "$3"
    git update-ref refs/remotes/origin/main "$3"
    trap - EXIT' new "$bundle" "$branch" "$3" "$project" || die "no clone of $3 from the bundle"
  rm "$bundle"
  started_from "$3"
  trap - EXIT
  echo "$made"
  ;;
refresh)
  [ $# = 3 ] || usage
  existing "$1"
  given "$2" "$3"
  probe
  take_in "$2"
  # shellcheck disable=SC2016 # expands inside
  sandbox -- /bin/bash --norc -ec '
    [ "$(git symbolic-ref -q HEAD)" = "refs/heads/$2" ] || { echo "agent-run: not on $2" >&2; exit 1; }
    [ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "agent-run: uncommitted changes" >&2; exit 1; }
    git fetch -q "$1" "+refs/*:refs/in/*"
    git merge -q --no-edit "$3" || { git merge --abort || true; exit 1; }
    git update-ref refs/remotes/origin/main "$3"' refresh "$bundle" "$branch" "$3" || die "'$1' not refreshed, it is as before"
  started_from "$3"
  ;;
serve)
  [ $# = 0 ] || usage
  [ -n "$OPENCODE_CONFIG" ] || die "the server is not switched on"
  # As for a login: without the rule agent-egress ends the server, and here it stays down.
  confirmed=$(stat -c %Y "$LOADED_FILE" 2>/dev/null) && [ $(($(date +%s) - confirmed)) -lt 300 ] || die "pf rule not confirmed in the last 5 minutes"
  password=""
  [ ! -r "$PASSWORD_FILE" ] || read -r password <"$PASSWORD_FILE" || true
  [ -n "$password" ] || die "no password in $PASSWORD_FILE"
  [ $((0$(stat -c %a "$PASSWORD_FILE") & 7)) = 0 ] && [ ! -w "$PASSWORD_FILE" ] || die "$PASSWORD_FILE must not be readable for everyone, or writable for $AGENT"
  workspace
  probe
  # As opencode runs commands and a project's start command. HOME: without the agent's own files, which could hide a fault or keep the server down.
  for shell in "$ZSH -c" "/bin/bash -lc"; do
    sandbox HOME="$T/ro" -- "${shell% *}" "${shell#* }" "command -v task-new" </dev/null >/dev/null || die "$shell does not find task-new: do the files in /etc replace PATH?"
  done
  ! sandbox -- nc -z -w 3 127.0.0.1 "$OPENCODE_PORT" 2>/dev/null || die "port $OPENCODE_PORT is taken"
  sandbox -- rm -rf "$T/home/.agents" || die "$T/home/.agents cannot be removed"
  # The password goes through a pipe, never in arguments. With --stdio opencode hides it from its tools, and ends with stdin: a pipe that this process holds open itself.
  # shellcheck disable=SC2016 # expands inside
  # The sandbox refuses the file watcher, and a refused watch can crash the server (docs/dev/agent-opencode.md).
  launch="exec" sandbox OPENCODE_CONFIG_DIR="$OPENCODE_CONFIG" OPENCODE_CONFIG_PROJECT_DISABLE=1 \
    OPENCODE_DISABLE_AUTOUPDATE=1 OPENCODE_DISABLE_MODELS_FETCH=1 OPENCODE_DISABLE_CLAUDE_CODE=1 OPENCODE_DISABLE_FILEWATCHER=1 -- /bin/bash --norc -ec '
    IFS= read -r OPENCODE_PASSWORD
    export OPENCODE_PASSWORD
    pipe=$TMPDIR/stdin.$$
    mkfifo "$pipe"
    [ ! -e "$HOME/serve.log" ] || mv -f "$HOME/serve.log" "$HOME/serve.log.1"
    exec 0<>"$pipe" >"$HOME/serve.log" 2>&1
    rm "$pipe"
    exec opencode serve --stdio --hostname 127.0.0.1 --port "$1"' serve "$OPENCODE_PORT" < <(printf '%s\n' "$password")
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
  [ $# = 2 ] || [ $# = 3 ] || usage
  existing "$1"
  if [ $# = 3 ]; then
    [ -n "$project" ] || die "only a project has tasks of its own"
    [[ $2 =~ ^[a-z0-9-]+$ && $2 != -* ]] || die "'$2' is not a task's name"
    branch=agent/$2
    shift
  fi
  [[ $2 = /* && $2 != *$'\n'* ]] || die "the result needs an absolute path without a newline"
  parent=$(realpath -e "$(dirname "$2")") || die "no directory for $2"
  # The agent could swap a file or folder in there for a link; a way that stays outside has nothing it can change.
  ! through_tasks "$(dirname "$2")" || die "$2 is inside $TASKS, or leads through it"
  file=$parent/$(basename "$2")
  [ ! -e "$file" ] && [ ! -L "$file" ] || die "$file exists already"
  probe
  set -C
  exec 3>"$file" || die "$file exists already, or cannot be created"
  sandbox -- git bundle create -q - "$(cat "$base")..refs/heads/$branch" >&3 3>&- || { rm -f "$file"; die "no bundle: is there a commit on $branch?"; }
  ;;
*) usage ;;
esac
