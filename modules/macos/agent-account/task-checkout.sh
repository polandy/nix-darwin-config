# Before task-new and task-remove, inside the sandbox: both run in a project's main checkout (docs/dev/agent-tasks.md).
me=${0##*/}
die() { echo "$me: $1" >&2; exit 1; }
named() { [[ $1 =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "'$1' is not a short name of a-z, 0-9 and -"; }

repo=$(git rev-parse --show-toplevel 2>/dev/null) || repo=""
[ "${repo%/*}" = "$PROJECTS_DIR" ] && [ -d "$repo/.git" ] || die "run it in a project's main checkout, $PROJECTS_DIR/<project>"
cd "$repo"
wt=$WORKTREES_DIR/${repo##*/}
