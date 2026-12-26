{ pkgs, ... }:

# Only the udev rules are wanted here, so install them straight from
# platformio's source instead of from platformio-core.udev: that is a side
# output of the whole Python application, so any break in platformio's Python
# closure fails udev-rules and with it the entire system build (2026-12-26:
# its pinned marshmallow 3.26.1 rejects flit_core 4; fixed in nixpkgs by PR
# 607168, not yet in nixos-unstable). The file is copied unmodified, exactly
# as platformio-core's postInstall does.
let
  platformioUdevRules = pkgs.runCommand "platformio-udev-rules" { } ''
    install -Dm644 ${pkgs.platformio-core.src}/platformio/assets/system/99-platformio-udev.rules \
      $out/lib/udev/rules.d/99-platformio-udev.rules
  '';
in
{
  services.udev.packages = [ platformioUdevRules ];
}
