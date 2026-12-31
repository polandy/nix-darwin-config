
# `task-remove <name>`: the worktree and its ports, not the branch.
force=()
for arg; do
  shift
  if [ "$arg" = --force ]; then force=(--force); else set -- "$@" "$arg"; fi
done
[ $# = 1 ] || die "usage: task-remove [--force] <name>"
named "$1"
git worktree list --porcelain | grep -qxF "worktree $wt/$1" || die "no task '$1' in this project"
# A removal that was cut short may have deleted .git first; git then refuses the rest.
[ ${#force[@]} = 0 ] || [ -e "$wt/$1/.git" ] || rm -rf "${wt:?}/$1"
# Without --force git refuses when there is uncommitted or untracked work.
git worktree remove "${force[@]}" "$wt/$1"
rm -f "$wt/.env-$1"
