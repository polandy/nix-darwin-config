# `task-start`: a project's start command in OpenCode, run in each new worktree, there also by task-new, inside the sandbox (docs/dev/agent-tasks.md).
die() { echo "task-start: $1" >&2; exit 1; }

worktree=${OPENCODE_WORKTREE_PATH-}
[ -n "$worktree" ] || die "only OpenCode and task-new run this, in a new worktree"
cd "$worktree"
slug=$(basename "$worktree") wt=$(dirname "$worktree")
branch=agent/$slug env=$wt/.env-$slug made=""
[[ $slug =~ ^[a-z0-9-]+$ ]] || die "'$slug' is not [a-z0-9-]+"
repo=$(git rev-parse --path-format=absolute --git-common-dir)
repo=${repo%/.git}
[ "$repo" = "$PROJECTS_DIR/${repo##*/}" ] && [ "$wt" = "$WORKTREES_DIR/${repo##*/}" ] ||
  die "$worktree is not in the project's folder of worktrees: run agent-run refresh for this project, or start the session in the main checkout and let the agent call task-new"
git show-ref -q --verify refs/remotes/origin/main || die "no origin/main: run agent-run refresh for this project"

# The caller removes the worktree of a failed start, but neither branch nor file.
undo() {
  [ -n "$made" ] || return 0
  rm -f "$env"
  git switch -q --detach && git branch -q -D "$branch"
}
trap undo EXIT
git switch -q --no-track -c "$branch" refs/remotes/origin/main
made=1

exec 9>"$WORKTREES_DIR/.lock"
flock 9
rm -f "$env"
used=" "
for file in "$WORKTREES_DIR"/*/.env-*; do
  [ -e "$file" ] || continue
  if [ -d "${file%/*}/${file##*/.env-}" ]; then used+="$(sed -n 's/^E2E_PORT=//p' "$file") "; else rm -f "$file"; fi
done
port=$FIRST_PORT last=$((FIRST_PORT + 10 * SLOTS))
while [[ $used = *" $port "* ]]; do port=$((port + 10)); done
[ "$port" -lt "$last" ] || die "$SLOTS tasks are open, remove one first"
printf '%s\n' "E2E_PORT=$port" "E2E_FEED_PORT=$((port + 1))" "E2E_OIDC_PORT=$((port + 2))" "E2E_CHRISTMAS_PORT=$((port + 3))" "PORT=$((port + 4))" >"$env"
exec 9>&-

if [ -f bun.lock ] || [ -f bun.lockb ]; then
  HTTPS_PROXY="http://127.0.0.1:$PROXY_PORT" bun install --frozen-lockfile --ignore-scripts
fi
made=""
