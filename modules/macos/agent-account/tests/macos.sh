#!/usr/bin/env bash
# Usage: modules/macos/agent-account/tests/macos.sh <agent-run> — the built agent-run in macOS' own sandbox. Adds the account, so only on a CI runner.
set -euxo pipefail
[ "${CI-}" = true ]
S=$(mktemp -d)
T=/Users/agent/experiments/t
sudo sysadminctl -addUser agent
sudo createhomedir -c -u agent >/dev/null
sudo mkdir -p /etc/agent-account /Users/andy
# In place of the proxy, which the probes connect to.
python3 -m http.server 47100 --bind 127.0.0.1 --directory "$S" &
trap 'kill $!' EXIT
curl -fsS -o /dev/null --retry 20 --retry-connrefused --retry-delay 1 http://127.0.0.1:47100/
git init -q "$S/repo"
git -C "$S/repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m base
git -C "$S/repo" bundle create -q "$S/in.bundle" HEAD
chmod -R a+rX "$S"
cp "$S/in.bundle" /Users/Shared/in.bundle
as_agent() { (cd / && sudo -H -u agent "$@"); }
as_agent "$1" new t /Users/Shared/in.bundle "$(git -C "$S/repo" rev-parse HEAD)"
[ "$(as_agent "$1" exec t -- echo ran)" = ran ]
# npm and Go start in the sandbox, with their caches in its home.
# shellcheck disable=SC2016 # expands in the sandbox
as_agent "$1" exec t -- bash -ec '
  echo "{\"name\":\"x\",\"lockfileVersion\":3,\"requires\":true,\"packages\":{\"\":{\"name\":\"x\"}}}" >package-lock.json
  echo "{\"name\":\"x\"}" >package.json
  task-install
  printf "module x\ngo 1.26\n" >go.mod
  printf "package main\nfunc main() { println(\"built\") }\n" >main.go
  [ "$(go run . 2>&1)" = built ]
  golangci-lint run
  case $(go env GOCACHE GOMODCACHE | tr "\n" :) in "$HOME"/*:"$HOME"/*:) ;; *) exit 1 ;; esac'
as_agent "$1" exec t -- chmod 500 "$T"
rc=0; as_agent "$1" exec t -- echo ran 2>"$S/err" || rc=$?
[ "$rc" = 70 ]
grep "move a directory out of the task directory" "$S/err"
