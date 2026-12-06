# Valve's Steam Link client, from its Raspberry Pi (arm64, Debian trixie) build.
#
# On a Pi, the `steamlink` .deb is only a launcher: it downloads this signed
# tarball from media.steampowered.com, installs udev rules with sudo, and runs
# steamlink.sh, which refuses non-Debian systems and reads the Pi revision from
# /proc/cpuinfo. None of that is needed here: we pin the tarball, and the
# wrapper below sets up the same environment steamlink.sh does.
#
# The app itself (bin/shell) bundles Qt 5.14 and SDL3, but links the *system*
# FFmpeg 7.1 (libavcodec.so.61, versioned symbols) -- the Pi's FFmpeg fork is
# where its hardware decoding comes from. Override `ffmpeg_7` to hand it a
# board's own request-API FFmpeg. See docs/steamlink.md.
#
# Valve replaces the tarball in place of an update; the old URL may vanish.
# Newest build: curl https://media.steampowered.com/steamlink/rpi/trixie/arm64/public_build.txt
{ lib
, stdenv
, fetchurl
, autoPatchelfHook
, dpkg
, makeWrapper
, ffmpeg_7
, zlib
, zstd
, glib
, dbus
, double-conversion
, fontconfig
, freetype
, harfbuzz
, libpng
, libjpeg8
, md4c
, libkrb5
, libdrm
, libgbm
, libglvnd
, libepoxy
, libinput
, mtdev
, systemd
, wayland
, libxkbcommon
, libusb1
, libx11
, libxcb
, libxcb-util
, libxcb-image
, libxcb-keysyms
, libxcb-render-util
, libxcb-wm
, libsm
, libice
, libxext
, libxcursor
, libxi
, libxrandr
, libxscrnsaver
, libxfixes
, libxtst
, libdecor
, pipewire
, libpulseaudio
, alsa-lib
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "steamlink";
  version = "1.4.5.327";

  src = fetchurl {
    url = "https://media.steampowered.com/steamlink/rpi/trixie/arm64/steamlink-rpi-trixie-arm64-${finalAttrs.version}.tar.gz";
    hash = "sha256-NMrCLzAejEZtWZWfh78utqjRXOi1NWY2HsUhZXHB4xg=";
  };

  # The launcher .deb, for its icons and desktop entry only.
  launcherDeb = fetchurl {
    url = "https://archive.raspberrypi.com/debian/pool/main/s/steamlink/steamlink_1.0.16_all.deb";
    hash = "sha256-N+ZWD6zMwT3IrjdG4FbXIBQRe/WRjLuA/HxEcoSK1QU=";
  };

  nativeBuildInputs = [ autoPatchelfHook dpkg makeWrapper ];

  # What bin/shell, the bundled Qt and its plugins link (steamlinkdeps.txt).
  buildInputs = [
    (lib.getLib ffmpeg_7)
    stdenv.cc.cc.lib
    zlib
    zstd
    glib
    dbus
    double-conversion
    fontconfig
    freetype
    harfbuzz
    libpng
    libjpeg8
    md4c
    libkrb5
    libdrm
    libgbm
    libglvnd
    libepoxy
    libinput
    mtdev
    systemd
    wayland
    libxkbcommon
    libusb1
    libx11
    libxcb
    libxcb-util
    libxcb-image
    libxcb-keysyms
    libxcb-render-util
    libxcb-wm
    libsm
    libice
  ]
  # The bundled SDL3 dlopen()s its video, audio and input backends. It lists
  # them in its .note.dlopen, which autoPatchelf reads and adds to its RPATH.
  ++ [
    libdecor
    libxext
    libxcursor
    libxi
    libxrandr
    libxscrnsaver
    libxfixes
    libxtst
    pipewire
    libpulseaudio
    alsa-lib
  ];

  # Backends in that note we don't have or want (OpenXR, GLES 1,
  # sndio, the Steamworks API).
  autoPatchelfIgnoreMissingDeps = [ "libopenxr_loader.so.1" "libGLES_CM.so.1" "libsndio.so.7" "libsteam_api.so" ];

  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/steamlink $out/bin
    cp -r bin lib Qt-5.14.1 LICENSE.txt ThirdPartyLegalNotices.* version.txt $out/share/steamlink/
    # VirtualHere's USB-over-IP daemons, built for the Pi 4/5 only.
    rm -f $out/share/steamlink/bin/vhusbdarmslpi*

    dpkg-deb -x $launcherDeb deb
    cp -r deb/usr/share/icons $out/share/
    install -Dm644 deb/usr/share/applications/steamlink.desktop -t $out/share/applications
    substituteInPlace $out/share/applications/steamlink.desktop \
      --replace-fail /usr/bin/steamlink $out/bin/steamlink

    # steamlink.sh, minus the Debian/Pi checks and the sudo steps.
    top=$out/share/steamlink
    makeWrapper $top/bin/shell $out/bin/steamlink \
      --chdir $top \
      --prefix PATH : $top/bin \
      --set QTDIR $top/Qt-5.14.1 \
      --set QT_PLUGIN_PATH $top/Qt-5.14.1/plugins \
      --prefix LD_LIBRARY_PATH : $top/lib:$top/Qt-5.14.1/lib \
      --set-default QT_QPA_PLATFORM xcb \
      --run 'export TMPDIR="''${XDG_RUNTIME_DIR:-/tmp}/steamlink"; rm -rf "$TMPDIR"; mkdir -p "$TMPDIR"' \
      --run 'export SDL_GAMECONTROLLERCONFIG_FILE="''${XDG_DATA_HOME:-$HOME/.local/share}/Valve Corporation/SteamLink/controller_map.txt"'
    runHook postInstall
  '';

  meta = {
    description = "Valve's Steam Link streaming client (Raspberry Pi arm64 build)";
    homepage = "https://help.steampowered.com/en/faqs/view/6424-467A-31D9-C6CB";
    license = lib.licenses.unfree;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "aarch64-linux" ];
    mainProgram = "steamlink";
  };
})
