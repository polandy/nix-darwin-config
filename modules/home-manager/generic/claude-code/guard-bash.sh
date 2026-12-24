# PreToolUse hook: blocks dangerous commands anywhere in a Bash call and asks before rm and mv outside
# ~/dev/worktrees (defense in depth, see docs/dev/ai-server.md).

# Claude Code runs the command when a hook exits with anything but 0 and 2.
trap '[ $? -eq 0 ] || exit 2' EXIT

input=$(cat)
raw=$(jq -rs 'if length == 1 and (.[0] | type) == "object" then .[0].tool_input.command // empty else error("bad input") end' <<<"$input")
[ -z "$raw" ] && exit 0
cmd=$raw
# grep works per line: also check the command with continuation lines joined.
nl=$'\\\n'
cmd+=$'\n'"${cmd//"$nl"/}"

# Command start: separator, optional VAR=x/env/xargs wrappers, optional quote, backslash or directory.
sep='(^|[;&|({`]|\$\(|-(exec|ok)(dir)?[[:space:]])'
prefix='[[:space:]]*(([A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*|env|command|exec|nohup|time|xargs|nice)([[:space:]]+-[^[:space:]]+)*[[:space:]]+)*(["'\''\\]|/[^[:space:]]*/)?'
start="${sep}${prefix}"
# End of a command name, allowing a closing quote.
end='["'\'']?([[:space:]]|$|[;&|)])'

block() {
  echo "Blocked by guard-bash hook: $1. Ask the user to run it themselves." >&2
  exit 2
}

check() {
  if printf '%s\n' "$cmd" | grep -Eq -- "$2"; then block "$1"; fi
}

check "privilege escalation" "${start}(sudo|su|doas)${end}"
check "system configuration" "${start}(sysctl|launchctl|pmset|diskutil|nvram|csrutil|systemsetup|defaults|chmod|chown|chflags)${end}"
check "network access" "${start}(curl|wget|nc|ncat|socat|ssh|scp|sftp)${end}"
check "nested shell" "${start}eval${end}|${start}(ba|z|fi|da)?sh[[:space:]]+-[a-z]*c"
check "inline script" "${start}(python[0-9.]*|perl|ruby|node|osascript)[[:space:]]+(-[a-zA-Z]*[ce]|--command|--eval)"
check "piping into a shell" "\|${prefix}(ba|z|fi|da)?sh${end}"
# Interpreters only when they read the script from stdin: `| python3 -m json.tool` is fine.
check "piping into an interpreter" "\|${prefix}(python[0-9.]*|perl|ruby|node|osascript)[\"']?[[:space:]]*(-[[:space:]]*)?($|[;&|)])"

# rm with both a recursive and a force flag, in any spelling or order.
rm_args=$(printf '%s\n' "$cmd" | grep -Eo -- "${start}rm[[:space:]][^;&|)]*" || true)
if printf '%s\n' "$rm_args" | grep -Eq -- '[[:space:]](-[a-zA-Z]*[rR]|--recursive)' &&
  printf '%s\n' "$rm_args" | grep -Eq -- '[[:space:]](-[a-zA-Z]*f|--force)'; then
  block "recursive forced delete"
fi
# Global options before the subcommand; a value may be a separate, quoted word.
value="(\"[^\"]*\"|'[^']*'|[^[:space:]\"'])+"
git="git([[:space:]]+(-[Cc]|--[a-z-]+)[[:space:]]+${value}|[[:space:]]+-${value})*[[:space:]]+"
# Matches --force-with-lease too; -f also inside a group of short flags (-fu, -uf).
check "history rewrite" "${git}(push[^;&|]*[[:space:]][\"']?(--force|-[46dnquv]*f|\+)|reset[[:space:]]+--hard|clean[[:space:]]+-[a-z]*f)"
# A project's settings can turn this hook off; the Edit deny rules cover only the file tools and commands Claude Code can parse.
settings='\.claude/settings(\.local)?\.json'
check "write to Claude Code settings" ">[|]?[[:space:]]*[\"']?[^[:space:];&|]*${settings}|${start}(cp|mv|ln|install|rsync|tee)[[:space:]][^;&|]*${settings}"
check "secret access" "(\.ssh/|\.aws/|\.gnupg/|\.config/sops/|(^|[[:space:]/\"'=])\.env([[:space:]]|$|\.|[\"'])|\.pem([[:space:]]|$|[\"'])|id_(rsa|ecdsa|ed25519|dsa)([[:space:]]|$|[\"']))"

# From here on: rm and mv. No ask rule covers them on a worker host, so what is not proven asks.
export LC_ALL=C

decide() { # decide <allow|ask> <reason>
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' "$1" "$2"
  exit 0
}
ask() { decide ask "guard-bash hook: rm, mv or find -delete, not provably limited to literal paths below ~/dev/worktrees"; }

# The word rm or mv (not --rm, rm.md or rm/x), or find's -delete.
mention='(^|[^A-Za-z0-9_.-])(rm|mv)([^A-Za-z0-9_./-]|$)|(^|[^A-Za-z0-9_-])-delete([^A-Za-z0-9_-]|$)'
mentions() { [[ $1 =~ $mention ]]; }

quoting=$'["\'\\\\]'
bare=${raw//"$nl"/}
bare=${bare//$quoting/}
if ! mentions "$raw" && ! mentions "$bare"; then exit 0; fi

cwd=$(jq -r '.cwd | strings' <<<"$input")
[[ $cwd == /* && -n ${HOME:-} ]] || ask
root=$(realpath -e -- "$HOME/dev/worktrees") || ask

moved=0   # a cd came before: relative paths are unknown
changed=0 # a command came before that may change where a path leads
others=0  # there is something besides rm and mv
sep=next  # what precedes the command: pipe or next

inside() { # inside <path>: strictly below the worktrees directory, both the entry itself and what it links to
  local path=$1 full parent
  [[ -n $path && $path != *[[:cntrl:]]* ]] || return 1
  if [[ $path != /* ]]; then
    ((moved == 0)) || return 1
    path=$cwd/$path
  fi
  full=$(realpath -m -- "$path") || return 1
  parent=$(dirname -- "$path") && parent=$(realpath -m -- "$parent") || return 1
  [[ $full == "$root"/?* && $parent/$(basename -- "$path") == "$root"/?* ]]
}

prove_paths() { # the current command is a plain rm or mv
  local k word options=1 paths=0
  for ((k = 1; k < ${#words[@]}; k++)); do
    word=${words[k]}
    if ((quoted[k] == 0)) && [[ $word == "2>/dev/null" || $word == "2>&1" || $word == ">/dev/null" ]]; then continue; fi
    ((literal[k])) || ask
    if ((options)) && [[ $word == -* ]]; then
      # BSD tools stop at the first path, GNU tools go on: an option behind a path is ambiguous.
      ((paths == 0 && quoted[k] == 0)) || ask
      if [[ $word == -- ]]; then
        options=0
      else
        [[ "${words[0]} $word" =~ ^(rm\ -[dfiIPrRvW]+|mv\ -[finv]+)$ ]] || ask
      fi
      continue
    fi
    inside "$word" || ask
    paths=$((paths + 1))
  done
  if [[ ${words[0]} == mv ]]; then ((paths > 1)) || ask; else ((paths > 0)) || ask; fi
}

git_subcommand() {
  local k=1
  while [[ ${words[k]-} == -C ]]; do k=$((k + 2)); done
  printf '%s' "${words[k]-}"
}

only_text() { # only_text <separator after it>: in this command, rm and mv are data or its own subcommand
  case ${words[0]} in
    echo | printf) [[ $1 != pipe ]] ;;
    grep | rg) true ;;
    git) [[ $(git_subcommand) =~ ^(add|commit|diff|grep|log|mv|rm|show|status)$ ]] ;;
    gh) [[ ${words[1]-} =~ ^(pr|issue)$ ]] ;;
    docker) [[ "${words[1]-} ${words[2]-}" =~ ^(rm\ |(compose|container|image|network|volume)\ rm$) ]] ;;
    *) false ;;
  esac
}

harmless() { # creates no links, changes no variables
  case ${words[0]} in
    cd) moved=1 ;;
    "[" | cat | echo | grep | ls | mkdir | pwd | rg | test | true) true ;;
    git) [[ $(git_subcommand) =~ ^(add|commit|diff|log|show|status)$ ]] ;;
    *) false ;;
  esac
}

end_word() {
  if ((started)); then
    words+=("$word")
    literal+=("$is_literal")
    quoted+=("$is_quoted")
  fi
  word="" started=0 is_literal=1 is_quoted=0
}

end_command() { # end_command <separator after it>
  local entry
  end_word
  ((${#words[@]})) || return 0
  if [[ ${words[0]} =~ ^(rm|mv)$ ]] && ((quoted[0] == 0)); then
    [[ $sep != pipe && $1 != pipe ]] || ask
    ((changed == 0)) || ask
    prove_paths
    # A moved link leads elsewhere, and so does a path below it.
    [[ ${words[0]} == rm ]] || changed=1
  else
    others=1
    for entry in "${words[@]}"; do
      if mentions "$entry"; then only_text "$1" || ask; fi
    done
    harmless || changed=1
  fi
  sep=$1
  words=() literal=() quoted=()
}

add() { # add <text>
  word+=$1
  started=1
}

# Split into commands and words the way bash and zsh do; ask at anything that needs more than that.
words=() literal=() quoted=()
word="" started=0 is_literal=1 is_quoted=0 in_double=0
i=0
while ((i < ${#raw})); do
  c=${raw:i:1} next=${raw:i+1:1}
  i=$((i + 1))
  # Substitutions, also in double quotes.
  if [[ $c == '`' || $c$next == "\$(" ]]; then ask; fi
  # ${x:=y} and $[x=y] assign.
  if [[ $c$next == "\${" || $c$next == "\$[" ]]; then changed=1; fi
  if ((in_double)); then
    case $c in
      '"') in_double=0 ;;
      "\\")
        i=$((i + 1))
        [[ $next == $'\n' ]] || { add "$c$next" && is_literal=0; }
        ;;
      "$" | "!") add "$c" && is_literal=0 ;;
      *) add "$c" ;;
    esac
    continue
  fi
  case $c in
    " " | $'\t') end_word ;;
    $'\n' | ";") end_command next ;;
    "|")
      if [[ $next == "|" ]]; then
        i=$((i + 1))
        end_command next
      else
        end_command pipe
      fi
      ;;
    "&")
      if [[ $next == "&" ]]; then
        i=$((i + 1))
        end_command next
      elif [[ $next == ">" ]]; then
        add "$c" && is_literal=0
      else
        ask
      fi
      ;;
    ">" | "<")
      [[ $c$next != "<<" ]] || ask
      add "$c" && is_literal=0
      if [[ $next == ["&|"] ]]; then
        add "$next"
        i=$((i + 1))
      fi
      ;;
    "(" | ")") ask ;;
    "'")
      rest=${raw:i}
      part=${rest%%\'*}
      [[ $part != "$rest" ]] || ask
      add "$part" && is_quoted=1
      i=$((i + ${#part} + 1))
      ;;
    '"')
      add "" && is_quoted=1
      in_double=1
      ;;
    "\\")
      i=$((i + 1))
      [[ $next == $'\n' ]] || { add "$next" && is_quoted=1; }
      ;;
    "~")
      if ((started == 0)) && [[ $next == / ]]; then
        add "$HOME/"
        i=$((i + 1))
      else
        add "$c" && is_literal=0
      fi
      ;;
    "#")
      ((started)) || ask
      add "$c" && is_literal=0
      ;;
    "=")
      # zsh replaces =name at the start of a word.
      ((started)) || is_literal=0
      add "$c"
      ;;
    "$")
      [[ $next != ["'\""] ]] || ask
      add "$c" && is_literal=0
      ;;
    [A-Za-z0-9_./,:@%+-]) add "$c" ;;
    *) add "$c" && is_literal=0 ;;
  esac
done
((in_double == 0)) || ask
end_command next

((others)) || decide allow "guard-bash hook: every path is below ~/dev/worktrees"
exit 0
