# Hardware video decoding on the RK3576: FFmpeg and mpv that drive its stateless
# V4L2 decoder (rkvdec, the request API), zero-copy.
#
#   - FFmpeg: LibreELEC's request-API hwaccel patches, in their RK3576 order.
#     Upstream FFmpeg has no request-API hwaccel yet.
#   - mpv: PR 14690 (open), which lets the drmprime interops and dmabuf-wayland
#     take frames from that hwdevice, plus ./patches/mpv-hwdec-auto-v4l2request.patch
#     so hwdec=auto picks it, and ./patches/mpv-drmprime-gl-whole-frame-nv15.patch
#     so 10-bit frames can be drawn through OpenGL (libmpv, Jellyfin).
#
# The frame-reuse glitches we first saw (decoder overwriting a frame the
# compositor was still sampling) are fixed in the kernel, not here: see
# patches/media-videobuf2-dma-contig-implicit-sync.patch.
#
# Returns packages; import it with { pkgs }. Verified on tango 2026-12-05:
# 4K60 HEVC Main10 decodes bit-exact against software decode (>= 66 dB PSNR on
# every frame), and mpv's dmabuf-wayland output drops only at startup.
{ pkgs }:
let
  inherit (pkgs) lib;

  rev = "f8bb7196146c7df9ceea105244d1d4e77935e4aa"; # LibreELEC.tv master, 2026-12-04
  le = p: hash: pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/LibreELEC/LibreELEC.tv/${rev}/packages/multimedia/ffmpeg/patches/${p}";
    inherit hash;
  };
  # LibreELEC's order for DEVICE=RK3576: v4l2-request, detlev, v4l2-drmprime.
  lePatches = [
    (le "v4l2-request/0001-v4l2-request.patch" "sha256-r9BMICwnCBw1XY00tYpSxBQd4mQzAH4n7W4NIJPRDTw=")
    (le "v4l2-request/0002-v4l2-request-vc1.patch" "sha256-1wbZ+5PXSp64SF6O+poBxUsAUZuzg0TsHai6cNJWFYg=")
    (le "v4l2-request/0003-vc1-mpeg12-backports.patch" "sha256-HGoyH5GS0z7XPNe9HS93RE/3O9qpnO2ejjiePA6edjk=")
    (le "detlev/0001-hevc-Add-support-for-sps_st_rps-control.patch" "sha256-UsHlickIuULy247ZZZJM0kAU2GMuFl95AbyioKkxgMA=")
    (le "v4l2-drmprime/0001-v4l2-drmprime.patch" "sha256-NAbLTsoaovRNYhAqmaOT4TVFvZKmS9lam00g+67at64=")
  ];

  # --- Cross-compiled against native libraries -----------------------------------
  # Built under sierra's binfmt emulation, FFmpeg takes ~48 min and mpv ~6.5.
  # Here both are compiled by an x86_64 -> aarch64 cross gcc instead (~4 min and
  # ~1), but linked against the *native* aarch64 glibc and libraries, which
  # cache.nixos.org already has -- so only FFmpeg and mpv themselves are built,
  # and the box ends up with one glibc and the same libraries as everything
  # else. (Plain pkgsCross would cross-build the whole dependency tree: ~250
  # derivations for FFmpeg alone.)
  #
  # Checked 2026-12-05: FFmpeg has the same configure features as the native
  # build (bar CUDA/NVDEC, which nixpkgs only enables natively), identical
  # framemd5 for software decode, and only the native glibc in the closure.
  cross = import pkgs.path {
    localSystem = "x86_64-linux";
    crossSystem = pkgs.stdenv.hostPlatform.system;
  };
  nativeLibc = pkgs.stdenv.cc.libc;
  crossStdenv = cross.overrideCC cross.stdenv (cross.stdenv.cc.override {
    libc = nativeLibc;
    bintools = cross.stdenv.cc.bintools.override { libc = nativeLibc; };
  });

  # `name` from the cross package set, built with crossStdenv, with every
  # argument that the native build links against (is in its buildInputs) swapped
  # for the native package of the same name. Anything else -- the build tools --
  # stays spliced from the cross package set, so it runs on x86_64. Derived
  # rather than listed so a nixpkgs bump that adds a library can't quietly leave
  # a cross-built one behind.
  hybrid = name: args:
    let
      native = pkgs.${name};
      linked = map (d: d.drvPath) (
        lib.filter lib.isDerivation (native.buildInputs ++ (native.propagatedBuildInputs or [ ]))
      );
      isLinked = n:
        let
          r = builtins.tryEval (pkgs ? ${n} && lib.isDerivation pkgs.${n} && builtins.elem pkgs.${n}.drvPath linked);
        in
        r.success && r.value;
      nativeArgs = lib.genAttrs (lib.filter isLinked (lib.attrNames (lib.functionArgs native.override))) (n: pkgs.${n});
    in
    cross.${name}.override ({ stdenv = crossStdenv; } // nativeArgs // args);

  ffmpeg = (hybrid "ffmpeg" {
    # nixpkgs turns these off when cross-compiling, because cross-building
    # libass and libvpx is what breaks; we link the native ones.
    withAss = true;
    withVpx = true;
  }).overrideAttrs (o: {
    pname = o.pname + "-v4l2request";
    patches = (o.patches or [ ]) ++ lePatches;
    configureFlags = (o.configureFlags or [ ]) ++ [ "--enable-v4l2-request" "--enable-libudev" "--enable-libdrm" ];
    buildInputs = (o.buildInputs or [ ]) ++ [ pkgs.udev pkgs.libdrm ];
    # fate-libavcodec-avcodec trips over the request-API hwaccels' codec
    # metadata (and couldn't run on x86_64 anyway); LibreELEC skips FATE too.
    doCheck = false;
  });

  # --- mpv -----------------------------------------------------------------------
  mpvPr = sha: hash: pkgs.fetchpatch {
    url = "https://github.com/mpv-player/mpv/commit/${sha}.patch";
    inherit hash;
  };
  mpv-unwrapped = (hybrid "mpv-unwrapped" {
    inherit ffmpeg;
    # Linked as lua5_2_compat.withPackages, so `hybrid` can't spot it.
    inherit (pkgs) lua5_2_compat;
  }).overrideAttrs (o: {
    patches = (o.patches or [ ]) ++ [
      # PR 14690: hwdec=v4l2request with drmprime / dmabuf-wayland output.
      (mpvPr "1800573999b29a145de3eb303a0b51d840a6b3de" "sha256-CECMzV79pUftXww/hBqC+WCjrItf6lAnxXV4kxctPLc=")
      (mpvPr "beb3771179b45096702c0b15704bf5b0ca5f9d61" "sha256-0onIgpPMQKbgv7MjH/E2X8GMTgPwZ/rsbVzKlNaVxsM=")
      ./patches/mpv-hwdec-auto-v4l2request.patch
      # Ours: NV15 (10-bit) frames through the OpenGL interop, for libmpv
      # embedders like Jellyfin Desktop; without it they show no picture.
      ./patches/mpv-drmprime-gl-whole-frame-nv15.patch
    ];
    mesonFlags = (o.mesonFlags or [ ]) ++ [ "-Dv4l2request=enabled" ];
  });

  # --- Jellyfin Desktop, cross-compiled ---------------------------------------------
  # Same idea for a Qt/CMake app (~45 s instead of ~9 min emulated): link tango's
  # native Qt, but run Qt's code generators (moc, rcc, qmlcachegen...) from the
  # x86_64 Qt, which Qt 6 supports when cross-compiling via QT_HOST_PATH. Qt's
  # wrapper hook is rebuilt here so its launcher is compiled by our cross gcc
  # (against the native glibc) and it doesn't drag in a cross-built qtbase.
  # Checked 2026-12-05: same closure and same wrapper environment as the
  # emulated build.
  #
  # It renders through libmpv, directly and via mpvqt; both have to be this
  # libmpv, or the process loads two. mpvqt is small (about a minute emulated)
  # and built by KDE's mkKdeDerivation, which is harder to retarget, so it stays
  # emulated.
  build = cross.buildPackages;
  qtWrapHook = build.makeSetupHook {
    name = "wrap-qt6-apps-hook";
    propagatedBuildInputs = [ (build.makeBinaryWrapper.override { inherit (crossStdenv) cc; }) ];
  } "${pkgs.path}/pkgs/development/libraries/qt-6/hooks/wrap-qt-apps-hook.sh";
  mpvqt = pkgs.kdePackages.mpvqt.override { inherit mpv-unwrapped; };
  jellyfin-desktop = (cross.jellyfin-desktop.override {
    stdenv = crossStdenv;
    inherit mpv-unwrapped;
    inherit (pkgs) libcec SDL2 libxrandr cacert;
  }).overrideAttrs (o: {
    nativeBuildInputs = [ build.cmake build.ninja qtWrapHook ];
    buildInputs = (with pkgs.kdePackages; [ qtbase qtdeclarative qtwebchannel qtwebengine ]) ++ [
      # Before the cross gcc's own: link tango's libstdc++/libgcc_s (same gcc
      # version), not a cross-built copy that would bring a second glibc.
      (lib.getLib pkgs.stdenv.cc.cc)
      mpvqt
      mpv-unwrapped
      pkgs.libcec
      pkgs.SDL2
      pkgs.libxrandr
      pkgs.cacert
    ];
    cmakeFlags = (o.cmakeFlags or [ ]) ++ [
      "-DQT_HOST_PATH=${build.kdePackages.qtbase}"
      "-DQT_ADDITIONAL_HOST_PACKAGES_PREFIX_PATH=${build.kdePackages.qtdeclarative}"
    ];
    # Its "Hardware Decoding" setting defaults to "copy" (hwdec=auto-copy): mpv
    # reads each frame back to the CPU, which v4l2request can't do (FFmpeg has no
    # NV15 download), so it falls back to software decode. Default to "enabled"
    # (hwdec=auto, zero-copy); a profile that already saved a value keeps it.
    postPatch = (o.postPatch or "") + ''
      sed -i '/"value": "hardwareDecoding"/,/"default"/ s/"default": "copy"/"default": "enabled"/' \
        resources/settings/settings_description.json
      grep -A4 '"value": "hardwareDecoding"' resources/settings/settings_description.json | grep -q '"default": "enabled"'

      # mpv's default scalers (and HDR peak detection) cost the Mali-G52 about
      # half the frames of 4K60 video; its "fast" profile drops ~15 in 30 s.
      # Jellyfin reads no mpv.conf, so apply the profile where it sets mpv up.
      substituteInPlace src/player/PlayerComponent.cpp --replace-fail \
        'm_mpv->setProperty( "hwdec-codecs", "all");' \
        'm_mpv->setProperty( "hwdec-codecs", "all"); m_mpv->command(QStringList() << "apply-profile" << "fast");'
    '';
  });
in
{
  inherit ffmpeg mpv-unwrapped jellyfin-desktop;
  mpv = pkgs.mpv.override { inherit mpv-unwrapped; };
}
