# PreToolUse hook: blocks dangerous commands anywhere in a Bash call and asks before rm and mv outside
# ~/dev/worktrees (defense in depth, see docs/dev/ai-server.md).
# It catches rm and mv written as a command in any quoting, wrapper or block, by mistake or habit. It is no wall
# against a command that hides its name on purpose: a name put together from variables, escape codes or printed text,
# a script written to a file and run, history expansion, renaming through a variable. Account permissions are.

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

check_forced() { # check_forced <text>: rm with both a recursive and a force flag, in any spelling or order
  local rm_args
  rm_args=$(printf '%s\n' "$1" | grep -Eo -- "${start}rm[[:space:]][^;&|)]*" || true)
  if printf '%s\n' "$rm_args" | grep -Eq -- '[[:space:]](-[a-zA-Z]*[rR]|--recursive)' &&
    printf '%s\n' "$rm_args" | grep -Eq -- '[[:space:]](-[a-zA-Z]*f|--force)'; then
    block "recursive forced delete"
  fi
}
check_forced "$cmd"
# Global options before the subcommand; a value may be a separate, quoted word.
value="(\"[^\"]*\"|'[^']*'|[^[:space:]\"'])+"
git="git([[:space:]]+(-[Cc]|--[a-z-]+)[[:space:]]+${value}|[[:space:]]+-${value})*[[:space:]]+"
# Matches --force-with-lease too; -f also inside a group of short flags (-fu, -uf).
check "history rewrite" "${git}(push[^;&|]*[[:space:]][\"']?(--force|-[46dnquv]*f|\+)|reset[[:space:]]+--hard|clean[[:space:]]+-[a-z]*f)"
# A project's settings can turn this hook off; the Edit deny rules cover only the file tools and commands Claude Code can parse.
settings='\.claude/settings(\.local)?\.json'
settings_write=">[|]?[[:space:]]*[\"']?[^[:space:];&|]*${settings}|${start}(cp|mv|ln|install|rsync|tee)[[:space:]][^;&|]*${settings}"
check "write to Claude Code settings" "$settings_write"
secret="(\.ssh/|\.aws/|\.gnupg/|\.config/sops/|(^|[[:space:]/\"'=])\.env([[:space:]]|$|\.|[\"'])|\.pem([[:space:]]|$|[\"'])|id_(rsa|ecdsa|ed25519|dsa)([[:space:]]|$|[\"']))"
check "secret access" "$secret"

# From here on: rm and mv. No ask rule covers them on a worker host, so what is not proven asks.
export LC_ALL=C

decide() { # decide <allow|ask> <reason>
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"%s","permissionDecisionReason":"%s"}}\n' "$1" "$2"
  exit 0
}
ask() { decide ask "guard-bash hook: rm, mv or find -delete, not provably limited to literal paths below ~/dev/worktrees"; }

# Which rm or mv may start a command. The harmless forms are named here, all others go to the parser:
# - part of a longer literal word (format, rmdir, --platform) or of a variable's name ($form);
# - next to a dot or a dash, or before a slash (rm.md, pre-rm, --rm, rm/x).
# These prefixes only look like a longer word:
suspect='(^|[^a-z0-9_.-]'                                   # nothing literal, also the end of an expansion or a quote
suspect+='|\$[0-9]+|\$[^[:space:]/]*:[a-z][0-9]*'           # $1rm, and zsh's $x:trm
suspect+='|\\([ntrfv_]|x[0-9a-f]{1,2}|[0-7]{1,4})'          # '\nrm', an escape that some program reads
suspect+='|[<>]&[0-9]*-?|\$-|\$\{[^}]*-'                    # >&-rm, $-rm and ${x-rm}
suspect+="|(^|[[:space:]\"'\\\\])-[a-z0-9]+)"               # -Srm: a value glued to an option
suspect="$suspect(rm|mv)([^a-z0-9_./-]|$)"
# Taken apart by quotes, backslashes or continuation lines.
gap=$'(\\$?["\']|\\\\\n?)+'
suspect+="|(r${gap}m|m${gap}v)([^a-z0-9_./-]|$)"
# find's -delete.
suspect+='|(^|[^a-z0-9_-])-delete([^a-z0-9_-]|$)'
# Options that end in the letters.
long_options=(perm form inform outform keyform platform confirm noconfirm term norm)

mentions() { # mentions <text>: has an rm or mv in none of the harmless forms
  local text=${1,,} name # on a case-insensitive file system RM runs rm
  [[ $text == *rm* || $text == *mv* || $text == *-delete* || $text == *["\"'\\"]* ]] || return 1
  for name in "${long_options[@]}"; do text=${text//-"$name"/-_}; done
  # git grep -O<pager> and env -S<command>, also in a group of short flags.
  [[ $text =~ $suspect || $1 =~ -[A-Za-z0-9]*[OS]([Rr][Mm]|[Mm][Vv])([^A-Za-z0-9_./-]|$) ]]
}

quoting=$'["\'\\\\]'
bare=${raw//"$nl"/}
# $'...' and $"..." are quotes, too.
bare=${bare//\$[\'\"]/}
bare=${bare//$quoting/}
if ! mentions "$raw" && ! mentions "$bare"; then exit 0; fi

# The parser's time grows with the square of the length.
max_length=10000
((${#raw} <= max_length)) || ask

cwd=$(jq -r '.cwd | strings' <<<"$input")
[[ $cwd == /* && -d $cwd && -n ${HOME:-} ]] || ask
cwd_real=$(realpath -e -- "$cwd") || ask
root=$(realpath -e -- "$HOME/dev/worktrees") || ask

doubt=0   # something is not proven: ask at the end, unless a later command is blocked
moved=0   # a cd came before: relative paths are unknown
changed=0 # a command came before that may change where a path leads
others=0  # there is something besides rm and mv
printed=0 # rm or mv was printed
sep=next  # what precedes the command: pipe or next

protected() { # protected <path>: has a .claude or .git component
  [[ /${1,,}/ == */.claude/* || /${1,,}/ == */.git/* ]]
}

holds_cwd() { # holds_cwd <path>: is the working directory or a parent of it, however it is spelled
  local dir=$cwd_real
  while [[ -n $dir ]]; do
    if [[ $1 -ef $dir ]]; then return 0; fi
    dir=${dir%/*}
  done
  return 1
}

inside() { # inside <path>: strictly below the worktrees directory, both the entry itself and what it links to; sets full
  local path=$1 entry out resolved
  [[ -n $path && $path != *[[:cntrl:]]* ]] || return 1
  if [[ $path != /* ]]; then
    ((moved == 0)) || return 1
    path=$cwd/$path
  fi
  entry=$path
  while [[ $entry == */ ]]; do entry=${entry%/}; done
  [[ -n $entry ]] || return 1
  out=$(realpath -m -- "$path" "${entry%/*}/") || return 1
  mapfile -t resolved <<<"$out"
  ((${#resolved[@]} == 2)) || return 1
  full=${resolved[0]}
  entry=${resolved[1]}/${entry##*/}
  [[ $full == "$root"/?* && $entry == "$root"/?* ]] || return 1
  if protected "$path" || protected "$full" || protected "$entry" || holds_cwd "$full"; then return 1; fi
}

without_claude() { # without_claude <path>: no directory with a .claude in it; a search that fails or takes too long does not count
  local found
  [[ -d $1 ]] || return 0
  found=$(timeout 5 find "$1" -iname .claude -print -quit) || return 1
  [[ -z $found ]]
}

proven() { # the current command is a plain rm or mv, limited to paths below the worktrees directory
  local k word full options=1 paths=()
  for ((k = 1; k < ${#words[@]}; k++)); do
    word=${words[k]}
    if ((quoted[k] == 0)) && [[ $word == "2>/dev/null" || $word == "2>&1" || $word == ">/dev/null" ]]; then continue; fi
    ((literal[k])) || return 1
    if ((options)) && [[ $word == -* ]]; then
      # BSD tools stop at the first path, GNU tools go on: an option behind a path is ambiguous.
      ((${#paths[@]} == 0 && quoted[k] == 0)) || return 1
      if [[ $word == -- ]]; then
        options=0
      else
        [[ "${words[0]} $word" =~ ^(rm\ -[dfiIPrRvW]+|mv\ -[finv]+)$ ]] || return 1
      fi
      continue
    fi
    inside "$word" || return 1
    paths+=("$full")
  done
  if [[ ${words[0]} == mv ]]; then
    ((${#paths[@]} > 1)) || return 1
    unset 'paths[-1]' # the destination stays where it is
  fi
  ((${#paths[@]})) || return 1
  for full in "${paths[@]}"; do without_claude "$full" || return 1; done
}

check_words() { # the blocks above once more, on the words of the current command instead of the raw text
  local k word name rm=0 recursive=0 force=0 text
  # Quoted separators do not end a command.
  text=("${words[@]//[;&|$'\n']/_}")
  if [[ "${text[*]}" =~ $settings_write ]]; then block "write to Claude Code settings"; fi
  if [[ "${text[*]}" =~ $secret ]]; then block "secret access"; fi
  # env -S splits its argument into a command.
  if [[ " ${text[*]}" =~ [[:space:]/]env[[:space:]](.*[[:space:]])?(-[A-Za-z0-9]*S|--s[a-z-]*[=[:space:]])(.*) ]]; then
    check_forced "${BASH_REMATCH[3]}"
  fi
  for k in "${!words[@]}"; do
    word=${words[k]}
    if ((rm)); then
      if [[ $word == -- ]]; then break; fi
      if [[ $word =~ ^(-[A-Za-z]*[rR]|--r) ]]; then recursive=1; fi
      if [[ $word =~ ^(-[A-Za-z]*f|--f) ]]; then force=1; fi
    else
      # What is left behind the last expansion: it may be empty.
      name=${shapes[k]%%[<>]*}
      name=${name##*[/\(\`\$\}]}
      if [[ ${name,,} == rm ]]; then rm=1; fi
    fi
  done
  if ((recursive && force)) && ! only_text next; then block "recursive forced delete"; fi
}

stop() { # the parser cannot go on: ask, unless the rest shows an rm with both flags
  local rest=${raw:i} more
  end_word
  rest=${rest//"$nl"/}
  rest=${rest//[<>]&-/ }
  rest=${rest//>&/}
  rest=${rest//&>/}
  rest=${rest//$quoting/}
  read -ra more <<<"${rest%%[;&|$'\n']*}" || true
  words+=("${more[@]}")
  shapes+=("${more[@]}")
  if ((${#words[@]})); then check_words; fi
  check_forced "$rest"
  if [[ $c == "}" ]]; then
    # The end of a block: what follows is not an argument, but commands of its own.
    rest=${rest// \} /;}
    while read -ra words; do
      shapes=("${words[@]}")
      if ((${#words[@]})); then check_words; fi
    done <<<"${rest//[;&|]/$'\n'}"
  fi
  ask
}

git_subcommand() {
  local k=1
  while [[ ${words[k]-} == -C ]]; do k=$((k + 2)); done
  printf '%s' "${words[k]-}"
}

runs_program() { # rg and git grep can start a program that an option names
  local word
  for word in "${words[@]:1}"; do
    case ${words[0]} in
      rg) if [[ $word == --pre* || $word == --hostname-bin* ]]; then return 0; fi ;;
      git) if [[ $word == --op* || $word =~ ^-[A-Za-z0-9]*O ]]; then return 0; fi ;;
    esac
  done
  return 1
}

only_text() { # only_text <separator after it>: in this command, rm and mv are data or its own subcommand
  case ${words[0]} in
    echo) [[ $1 != pipe ]] ;;
    printf) [[ $1 != pipe && ${words[1]-} != -v* ]] ;;
    grep) true ;;
    rg) ! runs_program ;;
    git) [[ $(git_subcommand) =~ ^(add|commit|diff|grep|log|mv|rm|show|status)$ ]] && ! runs_program ;;
    gh) [[ ${words[1]-} =~ ^(pr|issue)$ ]] ;;
    docker) [[ "${words[1]-} ${words[2]-}" =~ ^(rm\ |(compose|container|image|network|volume)\ rm$) ]] ;;
    *) false ;;
  esac
}

renames() { # defines a function, an alias or another program for a name, also behind `then`, `{` or `noglob`
  local word
  case ${words[0]} in
    printf) if [[ ${words[1]-} == -v* ]]; then return 0; else return 1; fi ;; # -v can set zsh's functions[...]
    echo | grep | rg | git | gh | docker) return 1 ;;                          # all other words are arguments
  esac
  for word in "${words[@]}"; do
    if [[ $word =~ $renaming ]]; then return 0; fi
  done
  return 1
}

harmless() { # creates no links and no .claude, changes no variables
  case ${words[0]} in
    cd) moved=1 ;;
    "[" | cat | echo | grep | ls | pwd | test | true) true ;;
    mkdir) [[ "${words[*],,}" != *.claude* ]] ;;
    rg) ! runs_program ;;
    git) [[ $(git_subcommand) =~ ^(add|commit|diff|log|show|status)$ ]] ;;
    *) false ;;
  esac
}

end_word() {
  if ((started)); then
    words+=("$word")
    shapes+=("$shape")
    literal+=("$is_literal")
    quoted+=("$is_quoted")
  fi
  word="" shape="" started=0 is_literal=1 is_quoted=0
}

end_command() { # end_command <separator after it>
  local entry
  end_word
  ((${#words[@]})) || return 0
  check_words
  if [[ ${words[0]} =~ ^(rm|mv)$ ]] && ((quoted[0] == 0)); then
    if [[ $sep == pipe || $1 == pipe ]] || ((doubt || changed)) || ! proven; then doubt=1; fi
    # A moved link leads elsewhere, and so does a path below it.
    [[ ${words[0]} == rm ]] || changed=1
  else
    others=1
    # From here on, a name may stand for another command.
    if renames; then doubt=1; fi
    for entry in "${shapes[@]}"; do
      mentions "$entry" || continue
      only_text "$1" || doubt=1
      if [[ ${words[0]} == echo || ${words[0]} == printf ]]; then printed=1; fi
    done
    # What a loop or an if prints goes into the pipe behind it.
    if [[ $1 == pipe && ${words[0]} =~ ^(fi|done|esac|end)$ ]] && ((printed)); then doubt=1; fi
    harmless || changed=1
  fi
  sep=$1
  words=() shapes=() literal=() quoted=()
}

add() { # add <text> [shape]
  word+=$1
  shape+=${2-$1}
  started=1
}

# Split into commands and words the way bash and zsh do. "No decision" is only right for a command read to its end:
# stop at every construct that is not fully understood, since a lost quote turns commands into text.
plain_expansion='^\{[A-Za-z_][A-Za-z0-9_]*(:?[-+=?][A-Za-z0-9_./,:@%+-]*)?\}'
renaming='^(function|alias|hash)$|^(functions|[gs]?aliases|commands|BASH_ALIASES|BASH_CMDS)\['
expansion='^([A-Za-z_][A-Za-z0-9_]*|[0-9]+|[-@*#?!])'
descriptor='^([0-9]+|-)(.?)'
words=() literal=() quoted=()
# The shape of a word is its text with every $name cut to "$", so that the letters behind it stand out.
shapes=()
word="" shape="" started=0 is_literal=1 is_quoted=0 in_double=0
i=0
while ((i < ${#raw})); do
  c=${raw:i:1} next=${raw:i+1:1}
  i=$((i + 1))
  # Substitutions and arithmetic, also in double quotes.
  if [[ $c == '`' || $c$next == "\$(" || $c$next == "\$[" ]]; then stop; fi
  if [[ $c$next == "\${" ]]; then
    # Quotes and expansions nested in it follow rules of their own.
    [[ ${raw:i} =~ $plain_expansion ]] || stop
    changed=1 # ${x:=y} assigns
    add "$c${BASH_REMATCH[0]}" && is_literal=0
    i=$((i + ${#BASH_REMATCH[0]}))
    continue
  fi
  if [[ $c == "\\" ]]; then
    [[ -n $next ]] || stop
    # Without a blank before it, a continuation line can join two characters to an operator such as $( or <<.
    [[ $next != $'\n' ]] || ((i == 1)) || [[ ${raw:i-2:1} == [[:blank:]] ]] || stop
  fi
  if [[ $c == "$" && ${raw:i} =~ $expansion ]]; then
    part=${BASH_REMATCH[0]}
    i=$((i + ${#part}))
    if [[ ${part,,} == rm || ${part,,} == mv ]]; then add "$c$part" "$c{$part}"; else add "$c$part" "$c"; fi
    is_literal=0
    continue
  fi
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
        doubt=1
        end_command next
      fi
      ;;
    ">" | "<")
      [[ $c$next != "<<" ]] || stop
      add "$c" && is_literal=0
      if [[ $next == ["&|"] ]]; then
        add "$next"
        i=$((i + 1))
      fi
      if [[ $next == "&" && ${raw:i} =~ $descriptor ]]; then
        # The operator ends here, and in bash a command can follow ">&-" at once.
        add "${BASH_REMATCH[1]}"
        i=$((i + ${#BASH_REMATCH[1]}))
        end_word
        [[ -z ${BASH_REMATCH[2]} || ${BASH_REMATCH[2]} == [[:space:]\;\|\&\<\>\)] ]] || doubt=1
        continue
      fi
      # A comment, although the word has started.
      [[ ${raw:i:1} != "#" ]] || stop
      ;;
    # zsh ends a block at "}" even without a separator before it, and a command can follow at once.
    "(" | ")" | "}") stop ;;
    "'")
      rest=${raw:i}
      part=${rest%%\'*}
      [[ $part != "$rest" ]] || stop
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
      ((started)) || stop
      add "$c" && is_literal=0
      ;;
    "=")
      # zsh replaces =name at the start of a word.
      ((started)) || is_literal=0
      add "$c"
      ;;
    "$")
      [[ $next != ["'\""] ]] || stop
      add "$c" && is_literal=0
      ;;
    [A-Za-z0-9_./,:@%+-]) add "$c" ;;
    *) add "$c" && is_literal=0 ;;
  esac
done
((in_double == 0)) || stop
end_command next

((doubt == 0)) || ask
((others)) || decide allow "guard-bash hook: every path is below ~/dev/worktrees"
exit 0
