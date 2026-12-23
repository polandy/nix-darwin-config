# For macOS: nixpkgs' native-tls stops at TLS 1.2 there, Sigstore needs 1.3 (jdx/mise#16409, fixed in 2026.12.2). See docs/user/ammi.md.
{ lib, mise }:

if lib.versionAtLeast mise.version "2026.12.2" then mise else
mise.overrideAttrs {
  cargoBuildNoDefaultFeatures = true;
  cargoBuildFeatures = [ "rustls-native-roots" "vfox/vendored-lua" "self_update" ];
  # nixpkgs already ran this suite on the same source, with --all-features.
  doCheck = false;
}
