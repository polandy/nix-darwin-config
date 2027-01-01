# `door-sandbox`: puts the door's check, its git and their probes into macOS' sandbox (docs/dev/agent-tasks.md). Its own refusals exit 70.
# Never `env <name>=<value>`: everyone can read arguments, and git has the token in its environment.
STATE=$DOOR/state WORK=$DOOR/work CLONES=$DOOR/clones
die() { echo "door-sandbox: $1" >&2; exit 70; }

confine() { # confine <profile> <folder> <name>=<value>... -- <command>...: becomes the command
  local profile=$1 params=(-D "DIR=$2" -D "DOOR=$DOOR" -D "STATE=$STATE" -D "WORK=$WORK" -D "CLONES=$CLONES") text size
  shift 2
  while [ "$1" != -- ]; do params+=(-D "$1"); shift; done
  shift
  text=$(cat "$PROFILES/base.sb" "$PROFILES/$profile.sb") || die "a profile is missing"
  # The address space starts at hundreds of GiB on macOS, so the limit is what a shell has and 4 GiB more.
  { size=$("$PS" -o vsz= -p "$BASHPID") && ulimit -v $((size + 4 * 1024 * 1024)) && ulimit -c 0 && ulimit -t 300; } || die "the limits cannot be set"
  exec "$SANDBOX_EXEC" "${params[@]}" -p "$text" "$@"
}

confine_git() { # confine_git <folder> <online> <command>...
  confine git "$1" "ONLINE=$2" "PROXY_PORT=$PROXY_PORT" -- "${@:3}"
}

confine_check() { # confine_check <folder> <request> <projects> <off> <words> <words> <command>...
  confine check "$1" "REQUEST=$2" "PROJECTS=$3" "OFF=$4" "OFF_FOLDER=${4%/*}" "WORDS1=$5" "WORDS2=$6" -- "${@:7}"
}

command=${1-}
shift || true
case $command in
  check) # check <agent-door> check <flags>... <request>
    args=() words=() last="" quarantine="" projects="" off=""
    for arg; do
      case $last in
        -quarantine) quarantine=$arg ;;
        -projects) projects=$arg ;;
        -off) off=$arg ;;
        -words) words+=("$arg") ;;
        # The runner's is this script, and there is no sandbox within a sandbox.
        -git) arg=$GIT ;;
      esac
      args+=("$arg") last=$arg
    done
    [[ $quarantine =~ ^"$WORK"/check-[0-9]+/quarantine$ ]] || die "not a quarantine of the door"
    [[ $last =~ ^"$WORK"/[0-9]+\.[0-9]+\.[a-z0-9-]+$ ]] || die "not a request of the door"
    [[ $projects = /* && $off = /* && ${#words[@]} =~ ^[12]$ ]] || die "needs -projects, -off and one or two -words"
    confine_check "${quarantine%/*}" "$last" "$projects" "$off" "${words[0]}" "${words[-1]}" "${args[@]}"
    ;;
  git) # git --git-dir=<repository> <arguments>...
    dir=${1-}
    dir=${dir#--git-dir=}
    [[ ${1-} = --git-dir=* && ($dir = "$STATE/push" || $dir =~ ^"$CLONES"/[a-z0-9-]+\.git$) ]] || die "not a repository of the door"
    [ -O "$STATE" ] || die "only for the door's account: it ends all else that the account runs"
    # What a check left running outside of its process group. Not the door itself: pkill spares its ancestors.
    rc=0
    "$PKILL" -KILL -U "$EUID" || rc=$?
    [ "$rc" -le 1 ] || die "what is left running cannot be ended"
    online=no
    # Only for a connection does the door set this.
    if [ -n "${GIT_CONFIG_COUNT-}" ]; then
      online=yes
      export https_proxy="http://127.0.0.1:$PROXY_PORT" GIT_SSL_CAINFO="$CA_FILE"
    fi
    confine_git "$dir" "$online" "$GIT" "$@"
    ;;
  probe) # probe check|git|online: fails when a wall is missing
    kind=${1-}
    [[ $kind =~ ^(check|git|online)$ ]] || die "probe needs check, git or online"
    DIR=$(mktemp -d "$WORK/probe.XXXXXX") || die "no folder for the probes"
    NAME=${DIR##*/}
    [ "$kind" = check ] || { rmdir "$DIR"; DIR=$CLONES/$NAME; mkdir "$DIR"; }
    REQUEST=$WORK/$NAME.request OTHER=$WORK/$NAME.other
    WRITES=("$DIR/inside" "$DIR-beside" "$WORK/$NAME.write" "$CLONES/$NAME.write" "/private/tmp/$NAME.write")
    trap 'rm -f "$REQUEST" "$OTHER" "${WRITES[@]}"; rmdir "$DIR"' EXIT
    touch "$REQUEST" "$OTHER"
    # Another process of the account, with something in its environment and a port. It ends with this one.
    coproc HOLD { DOOR_PROBE=visible exec door-peek hold; }
    # shellcheck disable=SC2153 # made by coproc
    HOLD_ID=$HOLD_PID
    read -r HOLD_PORT <&"${HOLD[0]}"
    export STATE WORK CLONES REQUEST OTHER HOLD_ID HOLD_PORT
    probes=("$BASH" -uo pipefail "$PROFILES/probes.sh" "$kind")
    "${probes[@]}" outside "${WRITES[@]}"
    probes+=(inside "${WRITES[@]}")
    case $kind in
      check) (confine_check "$DIR" "$REQUEST" "$REQUEST" "$SETTINGS/door-off" "$REQUEST" "$REQUEST" "${probes[@]}") ;;
      git) (confine_git "$DIR" no "${probes[@]}") ;;
      online) (confine_git "$DIR" yes "${probes[@]}") ;;
    esac
    ;;
  *) die "usage: door-sandbox check|git|probe <arguments>..." ;;
esac
