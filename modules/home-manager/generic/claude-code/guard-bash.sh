# PreToolUse hook: blocks dangerous commands anywhere in a Bash call (defense in depth, see docs/dev/ai-server.md).

cmd=$(jq -r '.tool_input.command // empty')
[ -z "$cmd" ] && exit 0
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

exit 0
