# Moonlight: game streaming from Sunshine, on sierra (nixos/sierra/gamestream.nix)
# or romeo (nixos/romeo/gamestream.nix). It sits alongside Steam Link
# (./steamlink.nix), which pairs with Steam itself; see docs/steamlink.md for
# why sierra needs Sunshine for now.
#
# Built against the board's request-API FFmpeg (../_mixins/hardware/h96-max-m9/media.nix,
# the one Jellyfin's mpv uses), not nixpkgs' FFmpeg, which has no way to
# drive the RK3576's stateless decoders: with it Moonlight finds no hardware
# decoder and decodes in software. Moonlight takes any hwaccel whose frames
# come out as DRM_PRIME and creates its device by type, so the out-of-tree
# v4l2request hwaccel needs no Moonlight changes.
#
# Pairing is one-time and by hand: pick the host in Moonlight on the TV, then
# type the PIN it shows into the host's Sunshine web UI.
{ pkgs, ... }:
let
  media = import ../_mixins/hardware/h96-max-m9/media.nix { inherit pkgs; };
in
{
  environment.systemPackages = [
    (pkgs.moonlight-qt.override { inherit (media) ffmpeg; })
  ];
}
