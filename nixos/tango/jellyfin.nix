# Jellyfin Desktop, on the board's hardware-decoding libmpv
# (../_mixins/hardware/h96-max-m9/media.nix).
{ pkgs, ... }:
let
  media = import ../_mixins/hardware/h96-max-m9/media.nix { inherit pkgs; };

  # The stock entry opens the desktop UI in a window; on a TV box we want the
  # 10-foot UI, fullscreen. Same name, so it shadows the stock one in Bigscreen's
  # app grid instead of sitting beside it.
  launcher = pkgs.makeDesktopItem {
    name = "org.jellyfin.JellyfinDesktop";
    desktopName = "Jellyfin";
    exec = "jellyfin-desktop --fullscreen --tv";
    icon = "org.jellyfin.JellyfinDesktop";
    startupWMClass = "org.jellyfin.JellyfinDesktop";
    categories = [ "AudioVideo" "Video" "Player" "TV" ];
  };
in
{
  environment.systemPackages = [
    (pkgs.lib.hiPrio launcher)
    media.jellyfin-desktop
    # For testing playback from a shell: mpv --hwdec=v4l2request --vo=dmabuf-wayland
    media.mpv
  ];
}
