
# `task-new <name>`: what OpenCode does for a new worktree, for an agent whose session started in the main checkout.
[ $# = 1 ] || die "usage: task-new <name>"
named "$1"
worktree=$wt/$1
if [ -e "$worktree" ] || git show-ref -q --verify "refs/heads/agent/$1"; then die "the name '$1' is taken, choose another"; fi

# A stop reaches the whole process group: wait until task-start has undone its part, then remove the worktree.
trap : HUP INT TERM
git worktree add -q --detach "$worktree"
OPENCODE_WORKTREE_PATH=$worktree task-start || { git worktree remove --force "$worktree"; exit 1; }
echo "$worktree is this task's folder, on the branch agent/$1. All further work goes there, none in $repo."
