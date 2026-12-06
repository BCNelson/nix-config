# YouTube: the official TV interface (youtube.com/tv), fullscreen in Chromium,
# decoding in hardware.
#
# Chromium's aarch64 builds include its V4L2 stateless decoder (nixpkgs sets
# use_v4l2_codec), which drives the RK3576's rkvdec directly -- the decoder
# FFmpeg/mpv use in ./jellyfin.nix. It's gated behind AcceleratedVideoDecoder
# and needs Wayland. rkvdec here does H.264 and HEVC only and YouTube serves no
# HEVC, so ./youtube-h264 steers YouTube to H.264, and answers the TV player's
# capability probes like a 1080p60 TV (without that it caps itself at 720p30).
# See docs/rk3576-av1.md for what VP9/AV1 would take.
#
# Verified on tango 2026-12-05 (Chromium 158): 1080p60 avc1 (itag 299) with
# V4L2VideoDecoder, one decoder interrupt per frame, ~20% CPU, ~1% dropped
# frames. The first launch spends ~70 s building the fontconfig cache.
#
# YouTube only serves the TV interface to TV-like user agents; a desktop
# browser is redirected to the regular site.
{ pkgs, ... }:
let
  userAgent = "Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) Version/6.0 TV Safari/537.36";

  youtube = pkgs.writeShellScriptBin "youtube-tv" ''
    exec ${pkgs.chromium}/bin/chromium \
      --user-data-dir="''${XDG_DATA_HOME:-$HOME/.local/share}/youtube-tv" \
      --ozone-platform=wayland \
      --enable-features=AcceleratedVideoDecoder,AcceleratedVideoDecodeLinuxGL,AcceleratedVideoDecodeLinuxZeroCopyGL \
      --ignore-gpu-blocklist \
      --load-extension=${./youtube-h264} \
      --user-agent=${pkgs.lib.escapeShellArg userAgent} \
      --no-first-run \
      --no-default-browser-check \
      --password-store=basic \
      --kiosk \
      --app=https://www.youtube.com/tv \
      "$@"
  '';

  launcher = pkgs.makeDesktopItem {
    name = "youtube-tv";
    desktopName = "YouTube";
    exec = "youtube-tv";
    icon = "video-television";
    categories = [ "AudioVideo" "Video" "TV" ];
    # The remote's YouTube button arrives as KEY_PROG1 (hwdb in the board
    # module), which Qt calls Launch (1). A default global shortcut, like
    # Konsole's Ctrl+Alt+T; the user can still rebind it.
    extraConfig."X-KDE-Shortcuts" = "Launch (1)";
  };
in
{
  environment.systemPackages = [ youtube launcher ];
}
