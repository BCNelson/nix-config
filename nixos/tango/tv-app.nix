# A streaming service as a TV app: one site, fullscreen in its own Chromium
# profile, with a Bigscreen launcher. Used by ./youtube.nix and ./disney-plus.nix.
#
# All of them share one Chromium with Widevine, so the box carries a single
# copy (the Widevine build is a full copy of the browser, ~600 MB). Widevine
# is unfree; nixpkgs fetches Google's CDM, and since Hydra doesn't build
# unfree packages, romeo builds this wrapper for tango.
#
# Video: Chromium's aarch64 builds include its V4L2 stateless decoder (nixpkgs
# sets use_v4l2_codec), which drives the RK3576's rkvdec -- H.264/HEVC only.
# It's gated behind AcceleratedVideoDecoder and needs Wayland. DRM-protected
# video never reaches it: Google's Linux Widevine CDM decrypts *and* decodes
# (Chromium picks DecryptingVideoDecoder first), in software. Tested
# 2026-12-05: dropping avc1 from the CDM manifest's x-cdm-codecs doesn't
# force decrypt-only, it makes EME refuse H.264 altogether.
{ pkgs }:
let
  inherit (pkgs) lib;
  chromium = pkgs.chromium.override { enableWideVine = true; };
in
{
  name,
  desktopName,
  url,
  icon ? "video-television",
  userAgent ? null,
  extensions ? [ ],
  # Qt key name for a default KDE global shortcut, e.g. "Launch (1)".
  shortcut ? null,
}:
let
  flags = [
    "--ozone-platform=wayland"
    "--enable-features=AcceleratedVideoDecoder,AcceleratedVideoDecodeLinuxGL,AcceleratedVideoDecodeLinuxZeroCopyGL"
    "--ignore-gpu-blocklist"
    "--no-first-run"
    "--no-default-browser-check"
    "--password-store=basic"
    "--kiosk"
    "--app=${url}"
  ]
  ++ lib.optional (extensions != [ ]) "--load-extension=${lib.concatStringsSep "," extensions}"
  ++ lib.optional (userAgent != null) "--user-agent=${userAgent}";

  script = pkgs.writeShellScriptBin name ''
    exec ${chromium}/bin/chromium \
      --user-data-dir="''${XDG_DATA_HOME:-$HOME/.local/share}/${name}" \
      ${lib.escapeShellArgs flags} "$@"
  '';
  launcher = pkgs.makeDesktopItem {
    inherit name desktopName icon;
    exec = name;
    categories = [ "AudioVideo" "Video" "TV" ];
    extraConfig = lib.optionalAttrs (shortcut != null) { "X-KDE-Shortcuts" = shortcut; };
  };
in
[ script launcher ]
