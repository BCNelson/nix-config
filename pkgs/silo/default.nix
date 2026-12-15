# Silo, a self-hosted media server (https://siloserver.org): the server and
# its FFmpeg. The NixOS module is modules/nixos/silo.nix.
#
# Not packaged (yet): the patched Jellyfin Web client Silo can serve on its
# Jellyfin port, which only TV apps that load their UI from the server (LG
# webOS) need.
#
# The approach follows github:zekurio/silo-nix (pins in JSON, FFmpeg as an
# overlay on nixpkgs' jellyfin-ffmpeg, the web bundle built separately and
# embedded). That repo carries no license, so this is our own build of the
# same idea, not a copy. Upstream has no releases: server.json pins a commit
# on main. ./update.sh moves both pins.
{ callPackage }:
let
  silo-ffmpeg = callPackage ./ffmpeg.nix { };
  silo-server = callPackage ./server.nix { inherit silo-ffmpeg; };
in
{
  inherit silo-ffmpeg silo-server;
}
