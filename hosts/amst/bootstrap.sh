#!/usr/bin/env bash
# Idempotent first-time setup of amst as the admin user, see docs/user/ai-server-setup.md. Must run in macOS' bash 3.2.
set -euo pipefail

REF=${REF:-main}
REPO_URL=https://github.com/polandy/nix-darwin-config.git
REPO_DIR=${REPO_DIR:-$HOME/dev/nix-darwin-config}
HOST=amst
# Set only by tests/bootstrap.sh.
ROOT=${BOOTSTRAP_ROOT:-}
NIX=$ROOT/nix/var/nix/profiles/default/bin/nix
BREW=$ROOT/opt/homebrew/bin/brew
OLLAMA=$ROOT/opt/homebrew/bin/ollama
OLLAMA_WAIT_SECONDS=300

step() { printf '\n\033[1m==> %s\033[0m\n' "$*"; }
skip() { printf '    already done: %s\n' "$*"; }
die() {
  printf '\033[31mError:\033[0m %s\n' "$*" >&2
  exit 1
}

# config_value <option> [<nix eval arguments>]
config_value() {
  local option=$1
  shift
  "$NIX" eval --raw "$REPO_DIR#darwinConfigurations.$HOST.config.$option" "$@"
}

# "<type> <key>" of each public key on stdin, without options and comments.
public_keys() {
  sed 's/^[[:space:]]*#.*//' | grep -oE '(ssh|ecdsa|sk)-[a-z0-9@.-]+ AAAA[A-Za-z0-9+/=]+' || true
}

# Prints the keys of the first list that the second one lacks.
missing_keys() {
  local key
  while read -r key; do
    if [ -n "$key" ] && ! grep -qxF -- "$key" <<<"$2"; then echo "$key"; fi
  done <<<"$1"
}

[ "$(uname)" = Darwin ] || die "run this on the Mac"
[ "$(id -u)" -ne 0 ] || die "run as your admin user, not as root (the script uses sudo itself)"
user=$(id -un)

step "FileVault"
if fdesetup isactive >/dev/null 2>&1; then
  die "FileVault is on: an unattended reboot would stop at the unlock screen.
       Run 'sudo fdesetup disable', wait until 'fdesetup status' reports
       decryption is finished, then run this script again."
fi
skip "FileVault is off"

step "Client that may use the server"
missing_files=""
for name in ollama node-exporter; do
  [ -s "$ROOT/etc/$name/allowed-clients" ] || missing_files="$missing_files $name"
done
if [ -z "$missing_files" ]; then
  skip "/etc/ollama/allowed-clients and /etc/node-exporter/allowed-clients (edit them to change clients)"
else
  if [ -z "${CLIENT_ADDRESS:-}" ]; then
    printf '    IPv4 address or CIDR of the client (stays on this Mac): '
    read -r CLIENT_ADDRESS || die "no client address: type it or set CLIENT_ADDRESS"
  fi
  octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
  # No /0: the API has no authentication.
  ipv4="^$octet\\.$octet\\.$octet\\.$octet(/(3[0-2]|[12][0-9]|[1-9]))?\$"
  [[ $CLIENT_ADDRESS =~ $ipv4 ]] || die "'$CLIENT_ADDRESS' is not an IPv4 address or CIDR (/1 to /32)"
fi

# Nothing after the switch may use sudo: Homebrew drops the cached password.
step "sudo (asked once, kept alive while the script runs)"
sudo -v
while kill -0 "$$" 2>/dev/null; do
  sudo -n true || true
  sleep 50
done >/dev/null 2>&1 &
keepalive=$!
trap 'kill "$keepalive" 2>/dev/null || true' EXIT

for name in $missing_files; do
  sudo install -d -m 755 -o root -g wheel "$ROOT/etc/$name"
  printf '%s\n' "$CLIENT_ADDRESS" | sudo tee "$ROOT/etc/$name/allowed-clients" >/dev/null
  sudo chmod 644 "$ROOT/etc/$name/allowed-clients"
  echo "    written: /etc/$name/allowed-clients"
  if sudo launchctl print "system/org.nixos.$name-pf" >/dev/null 2>&1; then
    sudo launchctl kickstart "system/org.nixos.$name-pf"
  fi
done

step "Homebrew (also installs the Xcode Command Line Tools, which bring git)"
if [ -x "$BREW" ]; then
  skip "Homebrew"
else
  installer=$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)
  NONINTERACTIVE=1 /bin/bash -c "$installer"
fi

step "Nix (Determinate Systems installer)"
if [ -x "$NIX" ]; then
  skip "Nix"
else
  installer=$(curl --proto '=https' --tlsv1.2 -sSf -L https://install.determinate.systems/nix)
  sh -s -- install --no-confirm <<<"$installer"
fi

step "Repository $REPO_URL ($REF) in $REPO_DIR"
if [ -d "$REPO_DIR/.git" ]; then
  skip "clone (not touching existing checkout; current branch: $(git -C "$REPO_DIR" branch --show-current))"
else
  mkdir -p "$(dirname "$REPO_DIR")"
  git clone --branch "$REF" "$REPO_URL" "$REPO_DIR"
fi

step "SSH logins after the switch"
primary_user=$(config_value system.primaryUser)
[ "$user" = "$primary_user" ] || die "run as $primary_user: after the switch no other account can log in over SSH"
configured=$(config_value my.headless.ssh.authorizedKeys --apply 'builtins.concatStringsSep "\n"' | public_keys)
[ -n "$configured" ] || die "the configuration has no SSH key for $user"
installed_keys=$ROOT/etc/ssh/nix_authorized_keys.d/$user
if [ -e "$installed_keys" ]; then
  current=$(public_keys <"$installed_keys")
elif [ -e "$HOME/.ssh/authorized_keys" ]; then
  current=$(public_keys <"$HOME/.ssh/authorized_keys")
else
  current=""
fi
lost=$(missing_keys "$current" "$configured")
[ -z "$lost" ] || die "the switch would lock out these keys, which can log in now:
$lost
       Add them to modules/macos/headless/authorized-keys.nix or remove them from this Mac, then run this script again."
if [ -n "${SSH_CONNECTION:-}" ] && [ -z "$current" ]; then
  die "you are logged in with a password, which stops working with the switch.
       Install a configured key first (ssh-copy-id), log in with it, then run this script again."
fi
echo "    only the $(grep -c . <<<"$configured") configured keys can log in, passwords cannot"

model=$(config_value my.ollama.defaultModel)

step "nix-darwin: switch to .#$HOST"
# --inputs-from: use the nix-darwin revision from flake.lock, not the registry's.
sudo "$NIX" run --inputs-from "$REPO_DIR" nix-darwin -- switch --flake "$REPO_DIR#$HOST"
export PATH=$ROOT/run/current-system/sw/bin:$PATH

if [ ! -e "$installed_keys" ] || [ -n "$(missing_keys "$configured" "$(public_keys <"$installed_keys")")" ]; then
  die "the SSH keys are not in $installed_keys. Keep this session open until a new login works."
fi

step "Model $model (the only one this script downloads)"
waited=0
until "$OLLAMA" list >/dev/null 2>&1; do
  [ "$waited" -lt "$OLLAMA_WAIT_SECONDS" ] ||
    die "Ollama does not answer after ${OLLAMA_WAIT_SECONDS}s: see ~/Library/Logs/ollama.log and /var/log/ollama-pf.log"
  sleep 5
  waited=$((waited + 5))
done
if "$OLLAMA" show "$model" >/dev/null 2>&1; then
  skip "$model"
else
  "$OLLAMA" pull "$model"
fi

step "Health check"
ollama-check --load || die "ollama-check found problems, see above. Fix them and run 'ollama-check --load' again."
printf '\nSetup complete. Before you log out, test a new SSH login from a client.\n'
