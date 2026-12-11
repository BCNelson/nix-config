# Amazon Order Exporter: captures Amazon orders and writes what each one
# bought into the notes of the matching Actual Budget transactions (romeo,
# budget.h.b.nel.family). Source: https://git.bcnelson.dev/bcnelson/AmazonExporter
#
# Release Firefox only loads Mozilla-signed add-ons, so this is the AMO
# *unlisted* signed XPI (not published on the store) that the repo's CI
# attaches to its Forgejo release, not a build from source: Mozilla's
# signature covers the exact bytes. New version: bump `version` in the repo's
# extension/manifest.json, push a v<version> tag (owner only), and once CI
# has published the release bump version + hash here (the job log prints
# the sha256).
{
  lib,
  stdenvNoCC,
  fetchurl,
}:
stdenvNoCC.mkDerivation (finalAttrs: {
  pname = "amazon-order-exporter";
  version = "1.4.1";

  src = fetchurl {
    url = "https://git.bcnelson.dev/bcnelson/AmazonExporter/releases/download/v${finalAttrs.version}/amazon-order-exporter-${finalAttrs.version}.xpi";
    hash = "sha256-kjB2EPjPbP+2KxFglrl74/+Ud41MpqJKwZjm6/VBjaI=";
  };

  dontUnpack = true;

  # Same layout as rycee's buildFirefoxXpiAddon, which home-manager's
  # programs.firefox.profiles.<name>.extensions.packages expects.
  installPhase = ''
    runHook preInstall
    install -Dm644 "$src" "$out/share/mozilla/extensions/{ec8030f7-c20a-464f-9b0e-13a3a9e97384}/${finalAttrs.passthru.addonId}.xpi"
    runHook postInstall
  '';

  passthru.addonId = "amazon-exporter@bcnelson";

  meta = {
    description = "Annotate Actual Budget transactions with what was bought on Amazon";
    homepage = "https://github.com/BCNelson/AmazonExporter";
    platforms = lib.platforms.all;
  };
})
