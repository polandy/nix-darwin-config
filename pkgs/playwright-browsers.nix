# Chromium for the Playwright version in Stella's lock file, which nixpkgs does not have yet. How to raise it: docs/user/ammi.md.
{ lib, linkFarm, playwright-driver }:

let
  # Revisions and browserVersion from packages/playwright-core/browsers.json of that version.
  version = "1.66.1";
  browserVersion = "161.0.8219.4";
  browser = name: revision: hash: {
    name = "${lib.replaceStrings [ "-" ] [ "_" ] name}-${revision}";
    path = (playwright-driver.components.${name}.override ({ inherit revision; } // lib.optionalAttrs (name != "ffmpeg") { inherit browserVersion; })).overrideAttrs { outputHash = hash; };
  };
in
linkFarm "playwright-browsers-${version}" [
  (browser "chromium" "1260" "sha256-qNcESJ1pNKZN6/VcS2zl/32yqTN7U1E8cVEm+PR1Kxw=")
  (browser "chromium-headless-shell" "1260" "sha256-RBm2Y0/3Q023tkelC9s4IX896LN35d4Qyuyhab+JBUk=")
  (browser "ffmpeg" "1013" "sha256-runukRDgLHIcOLqR/O8Kd3N7q73hXUc1YAPsdj3uqvs=")
]
