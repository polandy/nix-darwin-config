# SSH into one account by one key from host-local addresses only, see authorized-keys.sh. Used by ./fanind.nix and ../agent-account.
{ lib, pkgs }:
{ name, user, clientsFile, keyOptions, keyEnv, forwarding ? "no", extraConfig ? "" }:

let
  authorizedKeys = pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ pkgs.coreutils ];
    runtimeEnv = { CLIENTS_FILE = clientsFile; KEY_OPTIONS = keyOptions; } // keyEnv;
    # The quotes in KEY_OPTIONS are for sshd.
    excludeShellChecks = [ "SC2089" "SC2090" ];
    text = builtins.readFile ../pf-allowlist/clients.sh + builtins.readFile ./authorized-keys.sh;
  };
in
rec {
  command = "${authorizedKeys}/bin/${name}";
  sshdConfig = ''
    Match User ${user}
      AllowUsers ${user}
      AuthenticationMethods publickey
      AuthorizedKeysFile none
      # sshd refuses a program below the group-writable /nix/store.
      AuthorizedKeysCommand /bin/bash ${command}
      AuthorizedKeysCommandUser _sshd
      AllowTcpForwarding ${forwarding}
      AllowStreamLocalForwarding no
  '' + lib.optionalString (extraConfig != "") "  ${extraConfig}\n";
}
