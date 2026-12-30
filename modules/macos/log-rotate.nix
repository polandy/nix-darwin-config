# Package `<name> <file>...` around log-rotate.sh, for the daemons here.
pkgs: { name, maxSizeMb, keep }:

pkgs.writeShellApplication {
  inherit name;
  runtimeInputs = [ pkgs.coreutils pkgs.gzip ];
  runtimeEnv = {
    MAX_BYTES = toString (maxSizeMb * 1024 * 1024);
    KEEP = toString keep;
  };
  text = builtins.readFile ./log-rotate.sh;
}
