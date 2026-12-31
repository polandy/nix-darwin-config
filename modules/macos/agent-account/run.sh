# `agent-run`: starts a coding agent in the sandbox, as the agent's account (docs/user/ammi.md). Its own refusals exit 70; Vibe uses 0 to 3.
umask 077
LC_ALL=C
launch=""
server=${OPENCODE_DIR##*/}

die() { echo "agent-run: $1" >&2; exit 70; }
usage() {
  cat >&2 <<TEXT
usage: agent-run new <task> <bundle> <commit>
       agent-run refresh <task> <bundle> <commit>
       agent-run install <task>
       agent-run exec <task> -- <command>...
       agent-run vibe [--model <alias>] [--max-turns <n>] [--max-tokens <n>] [--time-limit <seconds>] <task> <prompt file>
       agent-run result <task> [<slug>] <file>
       agent-run tasks
       agent-run close [--discard] $server/<project> <slug>
       agent-run serve
A task is <name>, or $server/<project> for a project of the OpenCode server. <slug> is one of the project's worktrees.
TEXT
  exit 70
}

# sandbox [<name>=<value>...] -- <command>...: in the clone. The caller must not enter it: the agent can replace it.
sandbox() {
  local vars=()
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  [ -z "$V" ] || vars+=("VIBE_HOME=$V")
  [ -z "$BROWSERS" ] || vars+=("PLAYWRIGHT_BROWSERS_PATH=$BROWSERS")
  # The marker keeps nix-darwin's /etc/zshenv and /etc/bashrc from replacing PATH and adding the workers' limits; BASH_ENV undoes path_helper in a login bash.
  # --norc: with a socket as stdin, bash -c reads the task's ~/.bashrc.
  # shellcheck disable=SC2016 # expands inside
  ${launch:+"$launch"} /usr/bin/env -i HOME="$H" TMPDIR="$T/$SCRATCH" LANG=en_US.UTF-8 PATH="$BOX_PATH" __NIX_DARWIN_SET_ENVIRONMENT_DONE=1 BASH_ENV="$LOGIN_ENV" "${vars[@]}" \
    "$SANDBOX_EXEC" -D "T=$T" -D "ABOVE=${T%/*}" -D "BASE_COMMITS=$T/$BASE_COMMITS" -D "VIBE=$T/$VIBE" -f "$PROFILE" /bin/bash --norc -c 'cd "$0" && exec "$@"' "$D" "$@"
}

in_server() { T=$OPENCODE_DIR D=$OPENCODE_DIR/$PROJECTS H=$OPENCODE_DIR/$SERVER_HOME V=""; }

task() { # task <name>: T its sandbox, D the clone, H the home, V Vibe's folder if it has one, base_file the one with the commit it started from
  [[ $1 =~ ^($server/)?[a-z0-9-]+$ ]] || die "task name '$1' is not [a-z0-9-]+ or $server/<project>"
  [ "$1" != "$server" ] || die "$server is for projects: $server/<project>"
  local name=${1#*/}
  project=""
  if [[ $1 = */* ]]; then
    project=$name
    in_server
    D=$D/$project
  else
    T=$EXPERIMENTS_DIR/$name
    D=$T/$CODE H=$T/$TASK_HOME V=$T/$VIBE
  fi
  base_file=$T/$BASE_COMMITS/$name.commit branch=agent/$name
}

existing() { # existing <name>
  task "$1"
  [ -s "$base_file" ] || die "no task '$1'"
}

server_folders() { # every time, because the agent can remove all but the base commits
  in_server
  mkdir -p "$D" "$T/$WORKTREES" "$H" "$T/$SCRATCH" "$T/$BASE_COMMITS" || die "$T cannot be set up"
}

slug() { # slug <name>: one of the project's worktrees
  [ -n "$project" ] || die "only a project has tasks of its own"
  [[ $1 =~ ^[a-z0-9-]+$ && $1 != -* ]] || die "'$1' is not a task's name"
  branch=agent/$1 taken=$T/$BASE_COMMITS/$project.$1.taken
}

# OpenCode has one setting for the folder of all projects' worktrees, relative to the clone: this link leads to the project's own.
# shellcheck disable=SC2016 # expands inside
link_worktrees='link_worktrees() { # link_worktrees <project>
  mkdir -p "$WORKTREES_DIR/$1"
  [ -L "$WORKTREE_LINK" ] || rmdir "$WORKTREE_LINK" 2>/dev/null || [ ! -e "$WORKTREE_LINK" ]
  ln -sfn "$WORKTREES_DIR/$1" "$WORKTREE_LINK"
}'
in_project() { sandbox WORKTREES_DIR="$OPENCODE_DIR/$WORKTREES" WORKTREE_LINK="$WORKTREE_LINK" -- /bin/bash --norc -ec "$link_worktrees; $1" "${@:2}"; }

given() { # given <bundle> <commit>
  [[ $1 = /* ]] || die "the bundle needs an absolute path"
  [ -f "$1" ] && [ -r "$1" ] || die "no readable bundle $1"
  [[ $2 =~ ^[0-9a-f]{40}$ ]] || die "'$2' is not a full commit hash"
}

take_in() { # take_in <bundle>: a copy that the sandbox can read, but not change
  bundle=$(mktemp "$T/$BASE_COMMITS/bundle.XXXXXX")
  trap 'rm -f "$bundle"' EXIT
  cp "$1" "$bundle"
}

note() { echo "$1" >|"$2.new" && mv "$2.new" "$2"; } # note <commit> <file>

through_sandboxes() { # through_sandboxes <absolute path>: does the way there, link by link, enter a sandbox? By inode, so that no other spelling passes
  local at=/ rest=$1/ part link hops=0
  while [ -n "$rest" ]; do
    part=${rest%%/*} rest=${rest#*/}
    case $part in
    "" | .) continue ;;
    ..) at=$(dirname "$at"); continue ;;
    esac
    at=${at%/}/$part
    [ ! "$at" -ef "$EXPERIMENTS_DIR" ] || return 0
    [ ! "$at" -ef "$OPENCODE_DIR" ] || return 0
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

open_tasks() {
  sandbox PROJECTS_DIR="$OPENCODE_DIR/$PROJECTS" WORKTREES_DIR="$OPENCODE_DIR/$WORKTREES" BASE_COMMITS_DIR="$OPENCODE_DIR/$BASE_COMMITS" \
    SERVER_URL="http://127.0.0.1:$OPENCODE_PORT" -- "$OPEN_TASKS" "$@"
}

probe() {
  local said
  said=$(sandbox T="$T" BASE_COMMITS="$T/$BASE_COMMITS" VIBE="$V" AGENT_HOME="$AGENT_HOME" PRIMARY_HOME="$PRIMARY_HOME" PROXY_PORT="$PROXY_PORT" NIX="$(readlink -f "$NIX")" -- /bin/bash "$PROBES" </dev/null) || die "the sandbox does not hold, nothing started"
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
  made=$D
  if [ -n "$project" ]; then
    [ ! -e "$base_file" ] || die "project '$project' exists already"
    server_folders
    probe
    take_in "$2"
  else
    made=$T
    mkdir -p "$EXPERIMENTS_DIR"
    mkdir "$T" 2>/dev/null || die "task '$1' exists already, or $EXPERIMENTS_DIR is not writable"
    trap 'rm -rf "$T"' EXIT
    mkdir "$D" "$T/$BASE_COMMITS" "$H" "$T/$SCRATCH" "$V"
    bundle=$T/$BASE_COMMITS/bundle
    cp "$2" "$bundle"
  fi
  # The agent may be at work in the server's sandbox: only the sandbox touches it, and removes only what this call made.
  # shellcheck disable=SC2016 # expands inside
  in_project '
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
    [ -z "$4" ] || link_worktrees "$4"
    trap - EXIT' new "$bundle" "$branch" "$3" "$project" || die "no clone of $3 from the bundle"
  rm "$bundle"
  note "$3" "$base_file"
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
  in_project '
    [ -z "$4" ] || link_worktrees "$4"
    [ "$(git symbolic-ref -q HEAD)" = "refs/heads/$2" ] || { echo "agent-run: not on $2" >&2; exit 1; }
    [ -z "$(git status --porcelain --untracked-files=no)" ] || { echo "agent-run: uncommitted changes" >&2; exit 1; }
    git fetch -q "$1" "+refs/*:refs/in/*"
    git merge -q --no-edit "$3" || { git merge --abort || true; exit 1; }
    git update-ref refs/remotes/origin/main "$3"' refresh "$bundle" "$branch" "$3" "$project" || die "'$1' not refreshed, it is as before"
  note "$3" "$base_file"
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
  server_folders
  probe
  # As opencode runs commands and a project's start command. HOME: without the agent's own files, which could hide a fault or keep the server down.
  for shell in "$ZSH -c" "/bin/bash -lc"; do
    sandbox HOME="$T/$BASE_COMMITS" -- "${shell% *}" "${shell#* }" "command -v task-new" </dev/null >/dev/null || die "$shell does not find task-new: do the files in /etc replace PATH?"
  done
  ! sandbox -- nc -z -w 3 127.0.0.1 "$OPENCODE_PORT" 2>/dev/null || die "port $OPENCODE_PORT is taken"
  sandbox -- rm -rf "$H/.agents" || die "$H/.agents cannot be removed"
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
  [ -n "$V" ] || die "Vibe runs only in a task of its own, not in $server/<project>"
  [[ $2 = /* ]] || die "the prompt file needs an absolute path"
  [ -s "$2" ] && [ -r "$2" ] || die "no readable prompt in $2"
  probe
  sandbox -- curl -q -fsS -o /dev/null --noproxy '*' --max-time 15 "$MODEL_URL/models" || die "the model forward does not answer"
  # Emptied: settings, trust, hooks and agents that an earlier run left there would count too. The profile keeps it from being a link.
  # Vibe leaves read-only folders; inside, and one by one, so that each opens before find enters it.
  sandbox -- find "$V" -mindepth 1 -type d ! -perm -700 -exec chmod u+rwx {} \; || die "$V cannot be emptied"
  rm -rf "$V" || die "$V cannot be emptied"
  mkdir "$V" || die "$V cannot be created"
  # Vibe's skills; inside, because the agent can make its home a link.
  sandbox -- rm -rf "$H/.agents" || die "$H/.agents cannot be removed"
  ln -s "$CONFIG" "$V/config.toml"
  out=$T/$RESULTS/$(date +%Y%m%d-%H%M%S)
  echo "agent-run: output in $out" >&2
  sandbox -- vibe -p --approval-policy auto-approve --model "$model" --max-turns "$turns" --max-tokens "$tokens" --time-limit "$seconds" --output-dir "$out" <"$2"
  ;;
result)
  [ $# = 2 ] || [ $# = 3 ] || usage
  existing "$1"
  taken=""
  if [ $# = 3 ]; then
    slug "$2"
    shift
  fi
  [[ $2 = /* && $2 != *$'\n'* ]] || die "the result needs an absolute path without a newline"
  parent=$(realpath -e "$(dirname "$2")") || die "no directory for $2"
  # The agent could swap a file or folder in there for a link; a way that stays outside has nothing it can change.
  ! through_sandboxes "$(dirname "$2")" || die "$2 is inside $EXPERIMENTS_DIR or $OPENCODE_DIR, or leads through one of them"
  file=$parent/$(basename "$2")
  [ ! -e "$file" ] && [ ! -L "$file" ] || die "$file exists already"
  probe
  set -C
  exec 3>"$file" || die "$file exists already, or cannot be created"
  sandbox -- git bundle create -q - "$(cat "$base_file")..refs/heads/$branch" >&3 3>&- || { rm -f "$file"; die "no bundle: is there a commit on $branch?"; }
  exec 3>&-
  # For close and tasks: what this bundle holds, by its own header.
  if [ -n "$taken" ]; then
    tip=""
    while IFS= read -r line && [ -n "$line" ]; do
      if [[ $line =~ ^([0-9a-f]{40})\ refs/heads/ ]]; then tip=${BASH_REMATCH[1]}; fi
    done <"$file"
    [ -n "$tip" ] || die "$file holds no branch, so $branch does not count as taken out"
    note "$tip" "$taken" || die "$file is complete, but not noted: $branch does not count as taken out"
  fi
  ;;
tasks)
  [ $# = 0 ] || usage
  server_folders
  probe
  open_tasks list
  ;;
close)
  discard=()
  for arg; do
    shift
    if [ "$arg" = --discard ]; then discard=(discard); else set -- "$@" "$arg"; fi
  done
  [ $# = 2 ] || usage
  existing "$1"
  slug "$2"
  [ "$2" != "$project" ] || die "agent/$2 is the main checkout's branch, not a task's"
  probe
  # Without the file there is no server to ask.
  password=""
  if [ -e "$PASSWORD_FILE" ]; then
    [ -r "$PASSWORD_FILE" ] || die "$PASSWORD_FILE is not readable for $AGENT, nothing removed"
    read -r password <"$PASSWORD_FILE" || true
  fi
  password=${password//\\/\\\\}
  open_tasks close "$project" "$2" "${discard[@]}" < <(printf 'user = "opencode:%s"\n' "${password//\"/\\\"}")
  rm -f "$taken"
  ;;
*) usage ;;
esac
