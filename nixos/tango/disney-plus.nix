# Disney+: the website, fullscreen, with Widevine.
#
# Linux browsers only get Widevine L3 (software), so Disney+ serves at most
# 720p, and the CDM decodes it in software rather than on rkvdec (see
# ./tv-app.nix). Measured 2026-12-05 with a Widevine-encrypted 576p H.264
# test stream: ~55% of one core, no dropped frames, so 720p has headroom.
# disneyplus.com loads in this browser without an unsupported-browser block.
#
# There's no TV interface for browsers: it's the desktop site, so signing in
# and some navigation want a keyboard (USB, or KDE Connect from a phone).
{ pkgs, ... }:
let
  tvApp = import ./tv-app.nix { inherit pkgs; };
in
{
  environment.systemPackages = tvApp {
    name = "disney-plus";
    desktopName = "Disney+";
    url = "https://www.disneyplus.com/";
    icon = pkgs.fetchurl {
      name = "disney-plus.svg";
      url = "https://upload.wikimedia.org/wikipedia/commons/3/3e/Disney%2B_logo.svg";
      hash = "sha256-rQ6gfLZifCaNrnIdlkcBnm484bUcj0uo7I3fRhhUYUA=";
    };
  };
}
