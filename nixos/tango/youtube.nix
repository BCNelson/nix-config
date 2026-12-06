# YouTube: the official TV interface (youtube.com/tv), decoding in hardware.
#
# rkvdec (with our AV1 patch) does H.264, HEVC and 8-bit AV1, and the box's
# Chromium is built with its V4L2 AV1 decoder (h96-max-m9/chromium-hybrid.nix).
# YouTube serves no HEVC, and VP9 and 10-bit AV1 would decode on the CPU, so
# ./youtube-h264 steers YouTube to 8-bit AV1 or H.264, and answers the TV
# player's capability probes like a 1080p60 TV (without that it caps itself at
# 720p30). See docs/rk3576-av1.md.
#
# Verified on tango 2026-12-05 (Chromium 158): 1080p60 avc1 (itag 299) with
# V4L2VideoDecoder, one decoder interrupt per frame, ~20% CPU, ~1% dropped
# frames. And 2026-12-06, AV1: 1080p60 Big Buck Bunny as av1 profile main
# through V4L2VideoDecoder (AV1F), ~60 decoder interrupts a second, 1.5%
# dropped frames, clean picture. The first launch spends ~70 s building the fontconfig cache.
#
# YouTube only serves the TV interface to TV-like user agents; a desktop
# browser is redirected to the regular site.
{ pkgs, ... }:
let
  tvApp = import ./tv-app.nix { inherit pkgs; };
in
{
  environment.systemPackages = tvApp {
    name = "youtube-tv";
    desktopName = "YouTube";
    url = "https://www.youtube.com/tv";
    icon = pkgs.fetchurl {
      name = "youtube.svg";
      url = "https://upload.wikimedia.org/wikipedia/commons/0/09/YouTube_full-color_icon_%282017%29.svg";
      hash = "sha256-fROAuewbDLM/ZhsgM9E77KfETCxAiabRTElVX/4/Ir8=";
    };
    userAgent = "Mozilla/5.0 (SMART-TV; Linux; Tizen 6.0) AppleWebKit/537.36 (KHTML, like Gecko) Version/6.0 TV Safari/537.36";
    extensions = [ ./youtube-h264 ];
    # The remote's YouTube button arrives as KEY_PROG1 (hwdb in the board
    # module), which Qt calls Launch (1).
    shortcut = "Launch (1)";
  };
}
