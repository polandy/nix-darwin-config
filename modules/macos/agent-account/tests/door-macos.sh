#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/door-macos.sh <door-sandbox> <agent-door> <agent-proxy> — the built programs in macOS' own sandbox. Adds an account and its folders, so only on a CI runner.
exec 7>&2
BASH_XTRACEFD=7 # Not into what the test reads from standard error.
set -euxo pipefail
[ "${CI-}" = true ]
sandbox=$1 door=$2
D=/private/var/db/agent-door P=/private/var/spool/agent-door E=/private/etc/agent-account
S=/Users/Shared/door-test
mkdir "$S"
sudo sysadminctl -addUser _agent-door -UID 554
as_door() { (cd / && sudo -u _agent-door /usr/bin/env -i PATH=/usr/bin:/bin "$@"); }
sudo mkdir -p "$E"
sudo install -d -m 700 -o _agent-door "$D" "$D"/{state,work,clones,state/push,work/check-1} "$P" "$P"/{in,out,main}
echo '{"own":"o/own","nix-darwin-config":"polandy/nix-darwin-config"}' >"$S/projects"
echo zzprivatezz | sudo tee "$E/door-words" "$E/door-key.pem" "$E/door-app" >/dev/null
sudo chown _agent-door "$E"/door-*
sudo chmod 400 "$E"/door-*

"$3" -log "$S/proxy.log" -port 47201 github.com:443 &
proxy=$!
trap 'kill $proxy' EXIT
curl -sS -o /dev/null --retry 20 --retry-connrefused --retry-delay 1 http://127.0.0.1:47201/

for kind in check git online; do [ "$(as_door "$sandbox" probe "$kind")" = "probes passed" ]; done

# Each wall taken out once: exactly its probe must say so.
without() { # without <kind> <wall> <rule that opens it>
  echo "$3" >"$S/rule"
  sed "s|\"\$PROFILES/\$profile.sb\"|& $S/rule|" "$sandbox" >"$S/open"
  opened "$1" "$2"
}
opened() {
  local said
  chmod +x "$S/open"
  if said=$(as_door "$S/open" probe "$1" 2>&1); then return 1; fi
  [ "$said" = "door-sandbox probe, $1, inside: OPEN: $2" ]
}
without check "environment of another process" '(allow process-info*)'
without check "environment of another process" '(allow sysctl-read (sysctl-name-prefix "kern.procargs2."))'
without check "list of processes" '(allow sysctl-read (sysctl-name "kern.proc.all"))'
without check "signal to another process" '(allow signal)'
without check "system service" '(allow mach-lookup (global-name "com.apple.system.opendirectoryd.libinfo"))'
without check "system log" '(allow network-outbound (literal "/private/var/run/syslog"))'
without check "connection" '(allow network-outbound (remote ip "localhost:*"))'
without online "connection" '(allow network-outbound (remote ip "localhost:*"))'
without check "program of the system" '(allow process-exec* (literal "/usr/bin/true"))'
without check "read the key" "(allow file-read* (literal \"$E/door-key.pem\"))"
without check "read the App's IDs" "(allow file-read* (literal \"$E/door-app\"))"
without git "read the private words" "(allow file-read* (literal \"$E/door-words\"))"
without git "list the state" "(allow file-read* (literal \"$D/state\"))"
without check "list the work folder" "(allow file-read* (literal \"$D/work\"))"
without check "read another request" '(allow file-read* (regex #"/work/probe\.[^/]*\.other$"))'
for folder in in out main; do without git "list $folder" "(allow file-read* (literal \"$P/$folder\"))"; done
without check "write beside its folder" '(allow file-write* (regex #"-beside$"))'
without check "write in the work folder" '(allow file-write* (regex #"/work/probe\.[^/]*\.write$"))'
without git "write in the clones" '(allow file-write* (regex #"/clones/probe\.[^/]*\.write$"))'
without check "write in /tmp" '(allow file-write* (subpath "/private/tmp"))'
without check "write the request" '(allow file-write* (literal (param "REQUEST")))'
sed 's/ulimit -v [^&]*&&//' "$sandbox" >"$S/open"
opened check "6 GiB of memory"

# The real thing: a fetch over the proxy, a check that passes, git's output into a file that the profile does not name.
printf '#!/bin/sh\nexec "%s" git "$@"\n' "$sandbox" >"$S/door-git"
chmod +x "$S/door-git"
as_door "$door" fetch -projects "$S/projects" -clones "$D/clones" -git "$S/door-git" -git-url https://github.com -off "$E/door-off" nix-darwin-config
repo() { git -C "$S/repo" -c user.name=agent -c user.email=agent@localhost -c commit.gpgsign=false "$@"; }
git init -q -b main "$S/repo"
mkdir "$S/repo/.github"
echo scripts/ >"$S/repo/.github/agent-protected"
repo add .
repo commit -qm base
as_door git clone -q --bare -c safe.directory='*' "file://$S/repo" "$D/clones/own.git"
echo new >"$S/repo/new.txt"
repo add .
repo commit -qm "feat: a new file"
repo update-ref refs/judge/t HEAD
jq -nc --arg commit "$(repo rev-parse HEAD)" '{project: "own", task: "t", commit: $commit, title: "feat: a new file", body: "New."}' >"$S/request"
repo bundle create -q - refs/judge/t '^HEAD~' >>"$S/request"
sudo install -m 400 -o _agent-door "$S/request" "$D/work/1.0.t"
as_door "$sandbox" check "$door" check -owner 554 -timeout 1m -projects "$S/projects" -clones "$D/clones" -quarantine "$D/work/check-1/quarantine" \
  -git "$S/door-git" -off "$E/door-off" -words "$E/door-words" "$D/work/1.0.t" | grep -x passes
as_door "$sandbox" git --git-dir="$D/state/push" init --quiet --bare
# shellcheck disable=SC2016 # expands in the account
as_door sh -c '"$0" git --git-dir="$1/clones/own.git" bundle create --quiet - refs/heads/main >"$1/state/half"' "$sandbox" "$D"
as_door git bundle list-heads "$D/state/half" | grep refs/heads/main

# What a check left running ends with the next git.
peek=$(grep -o '/nix/store/[^:"]*-door-peek/bin' "$sandbox")/door-peek
coproc LEFT { as_door "$peek" hold; }
left=$! input=${LEFT[1]} # LEFT goes with the process.
read -r _ <&"${LEFT[0]}"
as_door "$sandbox" git --git-dir="$D/clones/own.git" rev-parse main
exec {input}>&- # If it is still there, it ends by itself now, with 0.
if wait "$left"; then exit 1; fi
