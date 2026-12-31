# `open-tasks list` and `open-tasks close <project> <task> [discard]`: agent-run tasks and close, inside the sandbox (docs/dev/agent-tasks.md).
die() { echo "agent-run: $1" >&2; exit 70; }

at() { # at <project> <task>
  project=$1 task=$2 branch=agent/$2
  repo=$PROJECTS_DIR/$1 wt=$WORKTREES_DIR/$1/$2
}

real() { [ "$(realpath -m "$1")" = "$1" ]; } # real <path>: no part of it is a link

head_of() { git -C "$wt" rev-parse -q --verify HEAD 2>/dev/null || true; }

uncommitted() { # what cannot be read counts as work
  local said
  [ -e "$wt/.git" ] || return 0
  said=$(git -C "$wt" status --porcelain --untracked-files=all --ignore-submodules=none 2>&1) || return 0
  [ -n "$said" ]
}

untaken() { # how many commits, on the branch or where the worktree stands, are neither in main nor in a result
  local file commit tips=() known=()
  for file in "$project.commit" "$project.$task.taken"; do
    commit=$(cat "$BASE_COMMITS_DIR/$file" 2>/dev/null) || continue
    ! git -C "$repo" cat-file -e "$commit^{commit}" 2>/dev/null || known+=("$commit")
  done
  if commit=$(git -C "$repo" rev-parse -q --verify "refs/heads/$branch"); then tips+=("$commit"); fi
  if [ -e "$wt/.git" ]; then
    commit=$(git -C "$wt" rev-parse -q --verify HEAD) || return 1
    tips+=("$commit")
  fi
  if [ ${#tips[@]} = 0 ]; then echo 0; else git -C "$repo" rev-list --count "${tips[@]}" --not "${known[@]}"; fi
}

row() { printf '%-20s %-28s %-16s %-12s %s\n' "$@"; }

list() {
  local found="" path age dirty taken
  for path in "$WORKTREES_DIR"/*/*; do
    real "$path" || continue
    [[ -d $path && ${path#"$WORKTREES_DIR/"} =~ ^([a-z0-9-]+)/([a-z0-9-]+)$ ]] || continue
    at "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    [ -n "$found" ] || row project task "last commit" uncommitted "taken out"
    found=1 dirty=no taken=no
    age=$(git -C "$wt" log --no-show-signature -1 --format=%cr 2>/dev/null) || age=unknown
    ! uncommitted || dirty=yes
    [ "$(untaken 2>/dev/null)" != 0 ] || taken=yes
    row "$project" "$task" "$(printable "$age")" "$dirty" "$taken"
  done
  [ -n "$found" ] || echo "no open tasks"
}

printable() { local text; text=$(tr -cd '[:print:]' <<<"$1"); echo "${text:0:300}"; }

server() { # server <path> <curl option>...: the answer, then the status on a line of its own; the password goes through a pipe
  printf '%s\n' "$login" | curl -q -sS -K - --noproxy '*' --max-time 60 -w '\n%{http_code}' -H 'content-type: application/json' "${@:2}" "$SERVER_URL$1"
}

find_id() { # id: the project's in the server; empty when no server runs, or it does not know the project
  local answer rc=0
  id=""
  answer=$(server /api/project 2>&1) || rc=$?
  # 7: nobody listens.
  [ "$rc" != 7 ] || return 0
  [ "$rc" = 0 ] && [ "${answer##*$'\n'}" = 200 ] || die "nothing removed: the OpenCode server does not answer as it should: $(printable "$answer")"
  id=$(jq -r --arg d "$repo" 'first(.[] | select(.canonical == $d).id) // empty' <<<"${answer%$'\n'*}") || die "nothing removed: the OpenCode server's answer is not understood"
}

refresh_list() { # the server learns only like this of worktrees that task-new made, or that are gone
  [ -z "$id" ] || server /api/worktree/refresh -d "$(jq -nc --arg p "$id" '{projectID: $p}')" >/dev/null || true
}

unmoved() { # directly before the removal: a commit beside the branch would be lost with the worktree
  [ -n "$discard" ] || [ "$(head_of)" = "$head" ] || die "nothing removed: '$task' got a commit meanwhile, run close again"
}

close() { # close [discard]
  local discard=${1-} forced=false force=() tip head out count why="" answer path
  # Behind a link could be a main checkout, or another project's task.
  for path in "$repo" "$wt"; do real "$path" || die "nothing removed: $path is a link or leads through one"; done
  [ -d "$repo/.git" ] || die "$repo is not a clone"
  head=$(head_of)
  tip=$(git -C "$repo" rev-parse -q --verify "refs/heads/$branch") || tip=""
  [ -n "$tip" ] || [ -e "$wt" ] || die "no task '$task' in $project"
  out=$(git -C "$repo" for-each-ref --format='%(worktreepath)' "refs/heads/$branch")
  [ -z "$out" ] || [ "$out" = "$wt" ] || die "nothing removed: $branch is checked out in $(printable "$out")"
  if [ -n "$discard" ]; then
    forced=true force=(--force)
  else
    [ ! -e "$wt" ] || ! uncommitted || why="work that is not committed"
    count=$(untaken) || count="not readable"
    [ "$count" = 0 ] || why+="${why:+, and }commits that no result has taken out ($count)"
    [ -z "$why" ] || die "nothing removed: '$task' has $why. Commit and take it out, or give it up with --discard"
  fi

  find_id
  if [ ! -e "$wt" ]; then
    :
  elif [ ! -e "$wt/.git" ]; then
    # A removal that was cut short: git refuses the rest.
    (cd "$WORKTREES_DIR/$project" && rm -rf "./$task")
  elif [ -n "$id" ]; then
    refresh_list
    unmoved
    answer=$(server /api/worktree -X DELETE -d "$(jq -nc --arg p "$id" --arg d "$wt" --argjson f "$forced" '{projectID: $p, directory: $d, force: $f}')") ||
      die "the OpenCode server broke off: look with agent-run tasks"
    [ "${answer##*$'\n'}" = 204 ] || die "nothing removed: the OpenCode server refuses: $(printable "$answer")"
  else
    unmoved
    git -C "$repo" worktree remove "${force[@]}" "$wt" || die "nothing removed"
  fi
  # Only this task's record, when its folder went another way; prune would drop those of others too.
  if [ ! -e "$wt" ] && [[ $'\n'$(git -C "$repo" worktree list --porcelain)$'\n' = *$'\n'"worktree $wt"$'\n'* ]]; then
    git -C "$repo" worktree remove --force "$wt" || die "the worktree is gone, but git keeps its record, and $branch stays"
  fi
  # Only at the commit that was looked at.
  [ -z "$tip" ] || git -C "$repo" update-ref -d "refs/heads/$branch" "$tip" || die "the worktree is gone, but $branch has moved meanwhile and stays: run close again"
  [ ! -d "$WORKTREES_DIR/$project" ] || (cd "$WORKTREES_DIR/$project" && rm -f "./.env-$task")
  refresh_list
}

case $1 in
list) list ;;
close)
  IFS= read -r login || true
  at "$2" "$3"
  close "${4-}"
  ;;
esac
