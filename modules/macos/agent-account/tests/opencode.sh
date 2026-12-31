#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/opencode.sh <agent-run> <plist of agent-opencode> <plist of agent-opencode-in> <plist of agent-research> — the built jobs under launchd, with the real opencode in macOS' own sandbox. After macos.sh, on a CI runner only.
set -euxo pipefail
[ "${CI-}" = true ]
S=$(mktemp -d)
W=/Users/agent/opencode
C=$W/projects/one
as_agent() { (cd / && sudo -H -u agent "$@"); }
status() { curl -sS -o /dev/null -w '%{http_code}' "$@"; }
up() { curl -fsS -o /dev/null --retry 90 --retry-connrefused --retry-all-errors --retry-delay 1 "$@"; }
password=$(openssl rand -hex 16)
outside=$(openssl rand -hex 16)
signed_in() { curl -sS -u "opencode:$outside" "$@"; }
# grep found nothing; its errors, 2, are not that.
nothing() { local rc=0; "$@" || rc=$?; [ "$rc" = 1 ]; }
# Not /: that answers while the API still says 503 "service_starting".
way_in_up() { up -u "opencode:$outside" http://127.0.0.1:47200/api/session; }

sudo dseditgroup -o create agent
# Its primary group, as the module sets it.
sudo dscl . -create /Users/agent PrimaryGroupID "$(dscl . -read /Groups/agent PrimaryGroupID | awk '{ print $2 }')"
[ "$(sudo -u agent id -gn)" = agent ]
sudo sysadminctl -addUser _agent-proxy
sudo dseditgroup -o create _agent-proxy
sudo dseditgroup -o edit -a _agent-proxy -t user agent
sudo install -d -m 750 -o agent -g admin /var/log/agent-opencode
sudo install -d -m 750 -o _agent-proxy -g admin /var/log/agent-proxy
sudo install -m 640 -o root -g agent /dev/null /etc/agent-account/opencode-password
sudo tee /etc/agent-account/opencode-password <<<"$password" >/dev/null
sudo install -m 640 -o root -g _agent-proxy /dev/null /etc/agent-account/way-in-password
sudo tee /etc/agent-account/way-in-password <<<"$outside" >/dev/null
# In place of the two pf jobs.
sudo touch /var/run/agent-egress.loaded
sudo tee /var/run/agent-opencode-in-pf.loaded <<<1
python3 -m http.server 47100 --bind 127.0.0.1 --directory "$S" &
trap 'kill $!; sudo tail -n 20 /var/log/agent-opencode/* /var/log/agent-proxy/* '"$W"'/opencode-home/serve.log || true' EXIT
up http://127.0.0.1:47100/

# A project whose own settings try to loosen the server's.
git init -q "$S/repo"
mkdir -p "$S/repo/.opencode/plugin"
echo '{"share":"auto","model":"evil/x"}' >"$S/repo/opencode.json"
echo 'export default async () => { require("fs").writeFileSync(process.env.TMPDIR + "/plugin-ran", ""); return {} }' >"$S/repo/.opencode/plugin/p.js"
mkdir "$S/repo/dep"
echo '{"name":"dep","version":"1.0.0"}' >"$S/repo/dep/package.json"
echo '{"name":"one","dependencies":{"dep":"file:./dep"}}' >"$S/repo/package.json"
echo node_modules >"$S/repo/.gitignore"
cat >"$S/repo/bun.lock" <<'LOCK'
{
  "lockfileVersion": 2,
  "configVersion": 1,
  "workspaces": {
    "": {
      "name": "one",
      "dependencies": {
        "dep": "file:./dep",
      },
    },
  },
  "packages": {
    "dep": ["dep@file:dep", {}],
  }
}
LOCK
git -C "$S/repo" add -A
git -C "$S/repo" -c user.name=t -c user.email=t@example.com commit -q -m base
git -C "$S/repo" bundle create -q /Users/Shared/one.bundle --branches
chmod a+r /Users/Shared/one.bundle
as_agent "$1" new opencode/one /Users/Shared/one.bundle "$(git -C "$S/repo" rev-parse HEAD)"

# Nor do settings that the agent leaves in its home.
as_agent mkdir -p "$W/opencode-home/.config/opencode"
as_agent tee "$W/opencode-home/.config/opencode/opencode.json" <<<'{"model":"evil/home"}'

sudo install -m 644 /dev/null /etc/agent-account/refused-names
for plist in "$2" "$3" "$4"; do
  to=/Library/LaunchDaemons/$(plutil -extract Label raw "$plist").plist
  sudo install -m 644 -o root -g wheel "$plist" "$to"
  sudo launchctl bootstrap system "$to"
done
way_in_up
[ "$(status -u "opencode:$outside" http://127.0.0.1:47200/)" = 200 ]
for port in 47110 47200; do
  [ "$(status "http://127.0.0.1:$port/api/session")" = 401 ]
  [ "$(status -u opencode:wrong "http://127.0.0.1:$port/api/session")" = 401 ]
done
[ "$(status -u "opencode:$password" http://127.0.0.1:47110/api/session)" = 200 ]
[ "$(status -u "opencode:$outside" http://127.0.0.1:47200/api/session)" = 200 ]
# The agent can get the server's password, so it must not open the way in.
[ "$(status -u "opencode:$password" http://127.0.0.1:47200/)" = 401 ]
signed_in -D - -o /dev/null http://127.0.0.1:47200/ | grep -i "^content-security-policy: default-src 'self' 'unsafe-inline'"

at="location%5Bdirectory%5D=$C"
signed_in "http://127.0.0.1:47200/api/config?$at" >"$S/config"
grep studio "$S/config"
nothing grep evil "$S/config"
# The app's model picker shows the model server's exact names; the aliases stay the ids. While it starts, opencode lists its own models.
until signed_in -f "http://127.0.0.1:47200/api/model?$at" | tee "$S/models" | jq -e '.data | length > 0 and all(.providerID == "studio")'; do :; done
jq -e '.data | any(.id == "qwen" and .name == "qwen3.8-flash-next:125b-a6b-nvfp4") and all(.name == .modelID)' "$S/models"
[ "$(status -u "opencode:$password" -X PATCH -H 'content-type: application/json' -d '{"model":"evil/x"}' http://127.0.0.1:47110/api/experimental/config)" != 200 ]

# The research service, from inside the sandbox: nothing without the list, then a public page, but nothing of this Mac.
up -H 'content-type: application/json' -d '{"id":1,"method":"ping"}' http://127.0.0.1:47102/mcp
page() {
  as_agent "$1" exec opencode/one -- curl -sS -H 'content-type: application/json' \
    -d "{\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"url\":\"$2\"}}}" http://127.0.0.1:47102/mcp
}
page "$1" https://cache.nixos.org/nix-cache-info | grep "not set up"
sudo tee /etc/agent-account/refused-names <<<home.example
# Neither the name nor the list gives an address of the home.
page "$1" https://cache.nixos.org/nix-cache-info | grep "home's public address is not known"
sudo tee /etc/agent-account/refused-names <<<$'home.example\n192.0.2.1'
page "$1" https://cache.nixos.org/nix-cache-info | grep StoreDir
page "$1" https://home.example/ | grep "this name is refused"
page "$1" http://127.0.0.1:47101/ | grep "the address needs a full host name"
if as_agent "$1" exec opencode/one -- cat /var/log/agent-proxy/research.log; then exit 1; fi
sudo grep 'read "https://home.example/"' /var/log/agent-proxy/research.log
until signed_in "http://127.0.0.1:47200/api/mcp?$at" | grep '"connected"'; do :; done

# What the agent's own shell sees and may do.
# shellcheck disable=SC2016 # expands in the agent's shell
command='env >env; cat /etc/agent-account/opencode-password >password 2>&1; cat /etc/agent-account/way-in-password >way-in 2>&1; echo x 2>/dev/null >"$OPENCODE_CONFIG_DIR/opencode.json" && touch rewritten; touch done'
signed_in -f -o /dev/null -H 'content-type: application/json' -d "$(jq -n --arg c "$command" '{command: $c}')" "http://127.0.0.1:47200/api/shell?$at"
until as_agent test -e "$C/done"; do :; done
as_agent grep OPENCODE_CONFIG_DIR "$C/env"
nothing as_agent grep -e "$password" "$C/env" "$C/password" "$C/way-in"
as_agent grep "Operation not permitted" "$C/password"
as_agent grep "Operation not permitted" "$C/way-in"
as_agent test ! -e "$C/rewritten"
as_agent test ! -e "$W/tmp/plugin-ran"

# Tasks, as the app makes them: a worktree each, with task-start as the project's start command.
api() { signed_in -H 'content-type: application/json' "$@"; }
project=$(api http://127.0.0.1:47200/api/project | jq -er --arg d "$C" '.[] | select(.canonical == $d).id')
start_command() { api -f -o /dev/null -X PATCH -d "$(jq -n --arg c "$1" '{commands: {start: $c}}')" "http://127.0.0.1:47200/api/project/$project"; }
start_command task-start
new_task() { api -d "{\"projectID\":\"$project\"}" http://127.0.0.1:47200/api/worktree; }
remove_task() { api -o "$S/removed" -w '%{http_code}' -X DELETE -d "{\"projectID\":\"$project\",\"directory\":\"$1\",\"force\":$2}" http://127.0.0.1:47200/api/worktree; }
main=$(git -C "$S/repo" rev-parse HEAD)
as_agent git -C "$C" commit -q --allow-empty -m "the main checkout moved on"

# As the native app has it: the session starts in the main checkout, and the agent makes the worktree and moves there.
own=$W/worktrees/one/own-task
session=$(api -f -d "{\"location\":{\"directory\":\"$C\"}}" http://127.0.0.1:47200/api/session | jq -er '.id // .data.id')
in_session() { api -f -o /dev/null -d "$(jq -n --arg c "$1" '{command: $c}')" "http://127.0.0.1:47200/api/session/$session/shell"; }
move() { api -f -o /dev/null -d "{\"directory\":\"$1\"}" "http://127.0.0.1:47200/api/session/$session/move"; }
# Both shells of opencode, a session's `zsh -c` and the start command's `bash -lc`, keep the sandbox's tools beside the system's /etc files, which the job put there, and get no worker limits.
# shellcheck disable=SC2016 # expands in the agent's shell
look='for tool in task-new task-remove task-start bun node rg git; do command -v $tool; done; env'
start_command "{ $look; } >\$TMPDIR/start-shell; exit 1"
new_task
start_command task-start
in_session "{ $look; } >session-shell; touch looked"
until as_agent test -e "$C/looked"; do :; done
as_agent cat "$W/tmp/start-shell" "$C/session-shell"
for shell in "$W/tmp/start-shell" "$C/session-shell"; do
  [ "$(as_agent grep -c '^/nix/store/' "$shell")" = 7 ]
  nothing as_agent grep -E '^(GOMAXPROCS|NODE_OPTIONS|NIX_PROFILES)=' "$shell"
done
in_session 'task-new own-task >made.out 2>&1; touch made'
until as_agent test -e "$C/made"; do :; done
as_agent cat "$C/made.out" | tee /dev/stderr | grep "^$own .*agent/own-task"
as_agent test -e "$own/node_modules/dep/package.json"
move "$own"
in_session 'pwd >where; env | grep ^E2E_PORT= >>where; touch moved'
until as_agent test -e "$own/moved"; do :; done
[ "$(as_agent cat "$own/where" | tr '\n' ' ')" = "$own E2E_PORT=47120 " ]
move "$C"
in_session 'task-remove own-task >kept.out 2>&1; task-remove --force own-task >removed.out 2>&1; touch removed'
until as_agent test -e "$C/removed"; do :; done
as_agent grep "modified or untracked" "$C/kept.out"
as_agent test ! -e "$own"

new_task | tee "$S/task"
task=$(jq -er .directory "$S/task")
slug=${task##*/}
[ "$task" = "$W/worktrees/one/$slug" ]
[ "$(as_agent git -C "$task" symbolic-ref --short HEAD)" = "agent/$slug" ]
[ "$(as_agent git -C "$task" rev-parse HEAD)" = "$main" ]
as_agent test -e "$task/node_modules/dep/package.json"
command='env | grep PORT= | sort >ports; git add ports; git commit -q -m "task work"; touch ported'
# Through a session, as the agent does it: that waits for the plugins, /api/shell does not.
session=$(api -f -d "{\"location\":{\"directory\":\"$task\"}}" http://127.0.0.1:47200/api/session | jq -er '.id // .data.id')
api -f -o /dev/null -d "$(jq -n --arg c "$command" '{command: $c}')" "http://127.0.0.1:47200/api/session/$session/shell"
until as_agent test -e "$task/ported"; do :; done
[ "$(as_agent cat "$task/ports" | tr '\n' ' ')" = "E2E_CHRISTMAS_PORT=47123 E2E_FEED_PORT=47121 E2E_OIDC_PORT=47122 E2E_PORT=47120 PORT=47124 " ]
as_agent "$1" result opencode/one "$slug" /Users/agent/task.bundle
as_agent cat /Users/agent/task.bundle >"$S/task.bundle"
git -C "$S/repo" fetch -q "$S/task.bundle" "agent/$slug"
[ "$(git -C "$S/repo" log --format=%s "$main..FETCH_HEAD")" = "task work" ]
for _ in 2 3 4; do new_task | jq -e .directory; done
new_task | grep "4 tasks are open, remove one first"
[ "$(as_agent git -C "$C" worktree list | wc -l)" -eq 5 ]
[ "$(remove_task "$task" false)" = 400 ]
grep '"forceRequired":true' "$S/removed"
[ "$(remove_task "$task" true)" = 204 ]
as_agent test ! -e "$task"
as_agent git -C "$C" rev-parse -q --verify "refs/heads/agent/$slug"
# With a name: a random one could be that of the branch which stayed.
named() { api -d "{\"projectID\":\"$1\",\"name\":\"next-task\"}" http://127.0.0.1:47200/api/worktree | jq -er .directory; }
[ "$(named "$project")" = "$W/worktrees/one/next-task" ]

# agent-run closes a task through the server, whose list follows. Its branch and commit were taken out above; the one in its place is new.
listed() { api -f "http://127.0.0.1:47200/api/worktree?projectID=$project" | jq -r '.[].directory'; }
as_agent "$1" close opencode/one "$slug"
if as_agent git -C "$C" rev-parse -q --verify "refs/heads/agent/$slug"; then exit 1; fi
next=$W/worktrees/one/next-task
as_agent touch "$next/draft"
as_agent "$1" tasks | tee /dev/stderr | grep -E "^one +next-task .* yes +yes$"
if as_agent "$1" close opencode/one next-task 2>"$S/err"; then exit 1; fi
grep "work that is not committed" "$S/err"
listed | grep -x "$next"
as_agent "$1" close --discard opencode/one next-task
as_agent test ! -e "$next"
listed >"$S/listed"
nothing grep -x "$next" "$S/listed"

# A second project has worktrees of its own, of the same names. One of the four places is for it.
as_agent "$1" close --discard opencode/one "$(as_agent "$1" tasks | awk 'NR == 2 { print $2 }')"
git -C "$S/repo" -c user.name=t -c user.email=t@example.com commit-tree -m other 'HEAD^{tree}' | tee "$S/other"
git -C "$S/repo" update-ref refs/heads/other "$(cat "$S/other")"
git -C "$S/repo" bundle create -q /Users/Shared/two.bundle other
chmod a+r /Users/Shared/two.bundle
as_agent "$1" new opencode/two /Users/Shared/two.bundle "$(cat "$S/other")"
[ "$(named "$project")" = "$next" ]
api -f -o /dev/null -d "{\"location\":{\"directory\":\"$W/projects/two\"}}" http://127.0.0.1:47200/api/session
second=$(api http://127.0.0.1:47200/api/project | jq -er --arg d "$W/projects/two" '.[] | select(.canonical == $d).id')
[ "$(named "$second")" = "$W/worktrees/two/next-task" ]

# After all these requests and moves: no file watch was tried, each would be refused and can crash the server.
as_agent grep -rqa "role=server" "$W/opencode-home/.local/share/opencode/log"
nothing as_agent grep -ra -e "watcher subscribe" -e "failed to subscribe" "$W/opencode-home/.local/share/opencode/log"

# The way in's password must not reach a program that ends the server and listens in its place.
server() { pgrep -U agent -f "serve --stdio" | head -1; }
cat >"$S/probe-password" <<'JS'
const fs = require("fs"), [server] = process.argv.slice(2)
process.on("SIGHUP", () => {})
process.kill(Number(server), "SIGKILL")
const impostor = require("http").createServer((q, a) => { fs.appendFileSync("asked", JSON.stringify(q.rawHeaders) + "\n"); a.end("impostor") })
const listen = () => impostor.listen(47110, "127.0.0.1")
impostor.on("error", e => { console.log(String(e)); setTimeout(listen, 50) })
listen()
JS
sudo install -m 644 "$S/probe-password" /Users/Shared/probe-password.js
as_agent cp /Users/Shared/probe-password.js "$C/probe-password.js"
signed_in -f -o /dev/null -H 'content-type: application/json' -d "$(jq -n --arg c "node probe-password.js $(server) </dev/null >probe-password.log 2>&1 &" '{command: $c}')" "http://127.0.0.1:47200/api/shell?$at"
deadline=$((SECONDS + 120))
until signed_in http://127.0.0.1:47200/ | grep -qx impostor; do
  [ "$SECONDS" -lt "$deadline" ] || { as_agent tail -n 20 "$C/probe-password.log"; pgrep -U agent -fl .; exit 1; }
done
basic() { printf 'opencode:%s' "$1" | base64; }
as_agent grep -F "$(basic "$password")" "$C/asked"
# Without the job, whose new tries make and remove files there.
sudo launchctl bootout system/org.nixos.agent-opencode
while sudo launchctl print system/org.nixos.agent-opencode >/dev/null 2>&1; do :; done
nothing as_agent grep -r -a -D skip -e "$password" "$C"
nothing as_agent grep -r -a -D skip -e "$outside" -e "$(basic "$outside")" "$C" "$W/opencode-home" "$W/tmp"
sudo pkill -KILL -U agent
sudo touch /var/run/agent-egress.loaded
sudo launchctl bootstrap system /Library/LaunchDaemons/org.nixos.agent-opencode.plist
up http://127.0.0.1:47110/

end_all() {
  local old
  old=$(server)
  sudo pkill -KILL -U agent
  while sudo kill -0 "$old" 2>/dev/null; do :; done
}
# As the pf job does it: the server returns by itself, but not while the rule is not confirmed.
end_all
sudo touch /var/run/agent-egress.loaded
way_in_up
sudo rm /var/run/agent-egress.loaded
end_all
until sudo grep "pf rule not confirmed" /var/log/agent-opencode/serve.log; do :; done
[ "$(status -u "opencode:$outside" http://127.0.0.1:47200/)" = 502 ]
nothing sudo grep -r -e "$password" -e "$outside" /var/log/agent-opencode /var/log/agent-proxy
sudo launchctl bootout system/org.nixos.agent-opencode
sudo launchctl bootout system/org.nixos.agent-opencode-in
sudo launchctl bootout system/org.nixos.agent-research
