# Pinned to the nuc's herdr-core version (nixos repo, system/nuc/herdr-core.nix): the nuc reaches ammi and amst
# as hc machines, and `hc update` cannot replace a store path. See docs/user/ammi.md.
{ lib, stdenvNoCC, fetchurl }:

stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "herdr-core";
  version = "0.1.22";

  # sha256 from https://releases.herdr.dev/core/<version>/manifest.json (target macos-aarch64).
  src = fetchurl {
    url = "https://releases.herdr.dev/core/${finalAttrs.version}/herdr-core-macos-aarch64.tar.gz";
    hash = "sha256-kHmNqt76jRJrkO8Lzb6cfdqcbPvwEaJHBlq12jSPNQ4=";
  };

  sourceRoot = ".";
  dontConfigure = true;
  dontBuild = true;
  # Signed and notarized upstream: stripping or patching would break the code signature.
  dontFixup = true;

  # Only the plain executable: upstream installs it, not the bundled "Herdr Core.app",
  # outside the home folder (docs/security.md of herdr-core).
  installPhase = ''
    runHook preInstall
    install -Dm755 herdr-core $out/bin/herdr-core
    ln -s herdr-core $out/bin/hc
    install -Dm644 LICENSE THIRD-PARTY-NOTICES -t $out/share/doc/herdr-core
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    $out/bin/herdr-core --version | grep -F ${finalAttrs.version}
  '';

  meta = {
    description = "herdr-core terminal server (hc), the host side of the herdr apps";
    homepage = "https://herdr.dev";
    license = lib.licenses.asl20;
    platforms = [ "aarch64-darwin" ];
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "hc";
  };
})
