# What Bigscreen's home screen shows: just the apps we use, as Favorites.
#
# The homescreen (plasma-bigscreen 6.8, containments/homescreen) has four rows:
# Favorites (~/.config/bigscreen-favs, one [Favs][<n>] group per app, in
# order), and Recent / Applications / Games. The last three list every desktop
# file on the system, which on a NixOS Plasma install is ~200.
#
# Favourites are written just before plasmashell starts, each login, since
# FavsManager reads its file once at startup. Editing them from the TV works
# until the next login, which puts this list back -- change it here.
#
# The three rows are switched off over the homescreen's own D-Bus interface
# (org.kde.biglauncher, what Bigscreen's settings page uses) once plasmashell
# is up. Writing showRecent etc. into the containment's group in
# plasma-org.kde.plasma.bigscreen-appletsrc beforehand did nothing (tested
# 2026-12-05); the effective copy ends up in plasmashellrc.
{ pkgs, lib, ... }:
let
  # Desktop-file IDs, in display order. Name, icon and command come from the
  # installed desktop files, so a launcher change can't leave a stale tile.
  favourites = [
    "org.jellyfin.JellyfinDesktop.desktop"
    "youtube-tv.desktop"
    "disney-plus.desktop"
    "steamlink.desktop"
    "com.moonlight_stream.Moonlight.desktop"
  ];

  layout = pkgs.writeShellScript "bigscreen-home-layout" ''
    set -eu
    cfg="''${XDG_CONFIG_HOME:-$HOME/.config}"
    apps=/run/current-system/sw/share/applications
    mkdir -p "$cfg"

    # Field from a desktop file's [Desktop Entry] (unlocalised key only).
    field() {
      sed -n '/^\[Desktop Entry\]/,/^\[/{s/^'"$2"'=//p}' "$1" | head -n1
    }

    favs="$cfg/bigscreen-favs"
    : > "$favs.tmp"
    i=0
    for id in ${lib.escapeShellArgs favourites}; do
      f="$apps/$id"
      if [ ! -f "$f" ]; then
        echo "missing $f, leaving it out" >&2
        continue
      fi
      {
        echo "[Favs][$i]"
        echo "categories=$(field "$f" Categories | sed 's/;$//; s/;/,/g')"
        echo "comment=$(field "$f" Comment)"
        echo "desktopPath=$f"
        echo "entryPath=$(field "$f" Exec)"
        echo "icon=$(field "$f" Icon)"
        echo "name=$(field "$f" Name)"
        echo "startupNotify=false"
        echo "storageId=$id"
        echo
      } >> "$favs.tmp"
      i=$((i + 1))
    done
    mv "$favs.tmp" "$favs"

  '';

  hideRows = pkgs.writeShellScript "bigscreen-hide-rows" ''
    call() {
      ${pkgs.systemd}/bin/busctl --user call org.kde.biglauncher /BigLauncher org.kde.biglauncher "$@"
    }
    # The interface appears once the homescreen containment has loaded.
    for _ in $(seq 1 60); do
      call showRecentActive >/dev/null 2>&1 && break
      sleep 1
    done
    for method in setShowRecent setShowApplications setShowGames; do
      call "$method" b false
    done
  '';
in
{
  systemd.user.services.bigscreen-hide-rows = {
    description = "Hide Bigscreen's Recent, Applications and Games rows";
    wantedBy = [ "plasma-plasmashell.service" ];
    after = [ "plasma-plasmashell.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = hideRows;
    };
  };

  systemd.user.services.bigscreen-home-layout = {
    description = "Set Bigscreen's home screen to our favourite apps";
    wantedBy = [ "plasma-plasmashell.service" ];
    before = [ "plasma-plasmashell.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = layout;
    };
  };
}
