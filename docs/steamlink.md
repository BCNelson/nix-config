# Steam Link on tango

Written 2026-12-05. Valve's Steam Link (Remote Play client) on tango (docs/h96-max-m9.md),
packaged from Valve's Raspberry Pi arm64 build: `pkgs/steamlink/package.nix`, enabled in
`nixos/tango/steamlink.nix`.

## Status

- **Runs on tango** (1.4.5.327, Plasma Bigscreen session): PipeWire audio, udev controller
  discovery, and it connects to Valve's Remote Play service. The missing `Serial` line in the
  RK3576's `/proc/cpuinfo` is not fatal.
- **Video is software-decoded for now** (stock nixpkgs `ffmpeg_7`). Hardware decode is the
  next step; see below.

## How Valve ships it

- The `steamlink` .deb in Raspberry Pi OS's archive (`archive.raspberrypi.com/debian`, 1.0.16)
  is only a launcher. It downloads a signed tarball from
  `https://media.steampowered.com/steamlink/rpi/<debian codename>/arm64/`, where
  `public_build.txt` names the current one. We pin the tarball (and take the icons and desktop
  entry from the .deb). Valve may remove old tarballs when it publishes a new one, so a
  vanished URL means: bump the version and hash.
- The tarball's `steamlink.sh` refuses non-Debian systems (`dpkg --print-architecture`), reads
  the Pi revision from `/proc/cpuinfo`, and installs udev rules with sudo. Our wrapper skips all
  of it and sets the same environment (bundled Qt, `TMPDIR`, controller map path).
- `bin/shell` bundles Qt 5.14 (menus over XWayland, `QT_QPA_PLATFORM=xcb`) and SDL3, and links
  the **system** FFmpeg 7.1: `libavcodec.so.61` / `libavutil.so.59`, with versioned symbols.
  The video goes out through Wayland (`linux_dmabuf` + `viewporter`), which KWin has.

## Hardware decode: what stands in the way

The video code is Raspberry Pi's `hello_drmprime` / `drmu` sample code. From the disassembly of
`bin/shell` (1.4.5.327, around 0x2d2a08):

1. It walks `avcodec_get_hw_config()` and takes the first config whose `pix_fmt` is 178
   (`AV_PIX_FMT_DRM_PRIME` in FFmpeg 7.1). It matches on the pixel format only, not on the
   device type.
2. It then calls `av_hwdevice_ctx_create(&ctx, 8 /* AV_HWDEVICE_TYPE_DRM */, NULL, NULL, 0)`.
   The DRM device type is hard-coded, because Raspberry Pi's FFmpeg fork runs its v4l2-request
   decoder on a DRM device.

LibreELEC's request-API patches (what `media.nix` uses) give the decoder its own device type,
`AV_HWDEVICE_TYPE_V4L2REQUEST`. Step 1 would pick it, but its init asks for a V4L2REQUEST
device and gets a DRM one, so it fails and Steam Link falls back to software decoding.

To get hardware decode:

- **FFmpeg 7.1 with v4l2-request.** `media.nix` patches FFmpeg 9; Steam Link needs the 7.1 ABI.
  LibreELEC 13 (`libreelec-13.0` branch) carries the request-API series for 7.1. The VDPU383
  HEVC fix (`detlev/0001-hevc-Add-support-for-sps_st_rps-control.patch`) needs backporting.
  Pass it in with `pkgs.steamlink.override { ffmpeg_7 = ...; }`.
- **Bridge the device type**, either with an `LD_PRELOAD` shim that turns
  `av_hwdevice_ctx_create(DRM, NULL)` into a V4L2REQUEST device (one call site), or by patching
  the hwaccel to accept a DRM device.
- Expect 8-bit only: HDR needs Steam Link's Vulkan renderer (panfrost has no Vulkan), and
  10-bit HEVC comes out as NV15, which KWin may not take as a dmabuf.

## Hosts

Steam Link pairs with the Steam client itself, not Sunshine. sierra runs Steam on its Plasma
desktop and is the natural host. romeo's gamestream session (`nixos/romeo/gamestream.nix`) runs
Steam in a headless sway, where Steam would need `-pipewire` to capture video (the client's own
strings say so) -- untested; a gamescope session is the other route.
