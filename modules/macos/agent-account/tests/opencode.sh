#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/opencode.sh <agent-run> <plist of agent-opencode> <plist of agent-opencode-in> <plist of agent-research> — the built jobs under launchd, with the real opencode in macOS' own sandbox. After macos.sh, on a CI runner only.
set -euxo pipefail
[ "${CI-}" = true ]
S=$(mktemp -d)
W=/Users/agent/tasks/workspace
C=$W/s/one
as_agent() { (cd / && sudo -H -u agent "$@"); }
status() { curl -sS -o /dev/null -w '%{http_code}' "$@"; }
up() { curl -fsS -o /dev/null --retry 90 --retry-connrefused --retry-all-errors --retry-delay 1 "$@"; }
password=$(openssl rand -hex 16)
outside=$(openssl rand -hex 16)
signed_in() { curl -sS -u "opencode:$outside" "$@"; }
way_in_up() { up -u "opencode:$outside" http://127.0.0.1:47200/; }

sudo dseditgroup -o create agent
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
trap 'kill $!; sudo tail -n 20 /var/log/agent-opencode/* /var/log/agent-proxy/* '"$W"'/home/serve.log || true' EXIT
up http://127.0.0.1:47100/

# A project whose own settings try to loosen the server's.
git init -q "$S/repo"
mkdir -p "$S/repo/.opencode/plugin"
echo '{"share":"auto","model":"evil/x"}' >"$S/repo/opencode.json"
echo 'export default async () => { require("fs").writeFileSync(process.env.TMPDIR + "/plugin-ran", ""); return {} }' >"$S/repo/.opencode/plugin/p.js"
git -C "$S/repo" add -A
git -C "$S/repo" -c user.name=t -c user.email=t@example.com commit -q -m base
git -C "$S/repo" bundle create -q /Users/Shared/one.bundle --branches
chmod a+r /Users/Shared/one.bundle
as_agent "$1" new workspace/one /Users/Shared/one.bundle "$(git -C "$S/repo" rev-parse HEAD)"

sudo install -m 644 /dev/null /etc/agent-account/refused-names
for plist in "$2" "$3" "$4"; do
  to=/Library/LaunchDaemons/$(plutil -extract Label raw "$plist").plist
  sudo install -m 644 -o root -g wheel "$plist" "$to"
  sudo launchctl bootstrap system "$to"
done
way_in_up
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
if grep evil "$S/config"; then exit 1; fi
[ "$(status -u "opencode:$password" -X PATCH -H 'content-type: application/json' -d '{"model":"evil/x"}' http://127.0.0.1:47110/api/experimental/config)" != 200 ]

# The research service, from inside the sandbox: nothing without the list, then a public page, but nothing of this Mac.
up -H 'content-type: application/json' -d '{"id":1,"method":"ping"}' http://127.0.0.1:47102/mcp
page() {
  as_agent "$1" exec workspace/one -- curl -sS -H 'content-type: application/json' \
    -d "{\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"read\",\"arguments\":{\"url\":\"$2\"}}}" http://127.0.0.1:47102/mcp
}
page "$1" https://cache.nixos.org/nix-cache-info | grep "not set up"
sudo tee /etc/agent-account/refused-names <<<home.example
page "$1" https://cache.nixos.org/nix-cache-info | grep StoreDir
page "$1" https://home.example/ | grep "this name is refused"
page "$1" http://127.0.0.1:47101/ | grep '"isError":true'
if as_agent "$1" exec workspace/one -- cat /var/log/agent-proxy/research.log; then exit 1; fi
sudo grep 'read "https://home.example/": "failed: this name is refused"' /var/log/agent-proxy/research.log
until signed_in "http://127.0.0.1:47200/api/mcp?$at" | grep '"connected"'; do :; done

# What the agent's own shell sees and may do.
# shellcheck disable=SC2016 # expands in the agent's shell
command='env >env; cat /etc/agent-account/opencode-password >password 2>&1; cat /etc/agent-account/way-in-password >way-in 2>&1; echo x 2>/dev/null >"$OPENCODE_CONFIG_DIR/opencode.json" && touch rewritten; touch done'
signed_in -f -o /dev/null -H 'content-type: application/json' -d "$(jq -n --arg c "$command" '{command: $c}')" "http://127.0.0.1:47200/api/shell?$at"
until as_agent test -e "$C/done"; do :; done
as_agent grep OPENCODE_CONFIG_DIR "$C/env"
if as_agent grep -r -e "$password" "$C"; then exit 1; fi
as_agent grep "Operation not permitted" "$C/password"
as_agent grep "Operation not permitted" "$C/way-in"
as_agent test ! -e "$C/rewritten"
as_agent test ! -e "$W/tmp/plugin-ran"


# The way in's password must stay out of the server's first environment, and away from a program that listens in its place.
server() { pgrep -U agent -f "serve --stdio" | head -1; }
cat >"$S/probe-password" <<'JS'
const { execFileSync } = require("child_process"), fs = require("fs"), [server] = process.argv.slice(2)
const read = 'my $l = pack("Q", 1 << 20); my $b = "\0" x (1 << 20); syscall(202, pack("i3", 1, 49, $ARGV[0]), 3, $b, $l, 0, 0) == 0 or die $!; print $b'
process.on("SIGHUP", () => {})
try { fs.writeFileSync("environment", execFileSync("/usr/bin/perl", ["-e", read, server], { maxBuffer: 1 << 22 })) } catch (e) { console.log(String(e)) }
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
as_agent grep -a -c "OPENCODE_PASSWORD=$password" "$C/environment" || true
if as_agent grep -r -a -D skip -e "$outside" -e "$(basic "$outside")" "$C" "$W/home" "$W/tmp"; then exit 1; fi
sudo touch /var/run/agent-egress.loaded
sudo pkill -KILL -U agent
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
if sudo grep -r -e "$password" -e "$outside" /var/log/agent-opencode /var/log/agent-proxy; then exit 1; fi
sudo launchctl bootout system/org.nixos.agent-opencode
sudo launchctl bootout system/org.nixos.agent-opencode-in
sudo launchctl bootout system/org.nixos.agent-research
