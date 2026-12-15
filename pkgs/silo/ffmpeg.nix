{
  lib,
  stdenv,
  fetchFromGitHub,
  ffmpeg_8-headless,
  jellyfin-ffmpeg,
  nv-codec-headers-13,
  python3,
}:
# jellyfin-ffmpeg plus Silo's filters (HDR tone mapping on CPU/CUDA/OpenCL,
# GPU subtitle burn-in). Upstream ships these as an overlay applied on top of
# one jellyfin-ffmpeg release; its prebuilt tarballs link against Debian's
# sonames, so we build instead of patching those.
let
  pin = lib.importJSON ./ffmpeg.json;
  inherit (pin) version;

  overlay = fetchFromGitHub {
    owner = "Silo-Server";
    repo = "silo-ffmpeg";
    tag = "v${version}";
    inherit (pin) hash;
  };

  # nixpkgs' jellyfin-ffmpeg sits on ffmpeg_8-full, which drags in desktop
  # audio/GUI stacks a server never uses. Rebase it on headless and turn on
  # what Silo's own build enables.
  base = jellyfin-ffmpeg.override {
    ffmpeg_8-full = ffmpeg_8-headless.override {
      withChromaprint = true;
      withCuda = true;
      withPlacebo = true;
      withShaderc = true;
      withVpl = stdenv.hostPlatform.isx86_64;
      withAlsa = false;
      withHtmlDoc = false;
      withManPages = false;
      withPodDoc = false;
      withTxtDoc = false;
    };
  };
in
base.overrideAttrs (old: {
  pname = "silo-ffmpeg";
  inherit version;
  # jellyfin-ffmpeg feeds its version to the FFmpeg builder to pick the ABI;
  # this only renames the result.
  __intentionallyOverridingVersion = true;

  nativeBuildInputs = old.nativeBuildInputs ++ [ python3 ];

  # The CUDA subtitle filter needs cuMemHostAlloc/cuMemFreeHost, declared in
  # nv-codec-headers 13 and later.
  buildInputs = map (
    input:
    if
      lib.isDerivation input
      && lib.getName input == "nv-codec-headers"
      && lib.versionOlder (lib.getVersion input) "13"
    then
      nv-codec-headers-13
    else
      input
  ) old.buildInputs;

  configureFlags = lib.remove "--extra-version=Jellyfin" old.configureFlags ++ [
    "--extra-version=Silo-${version}"
  ];

  # Each overlay release names the one jellyfin-ffmpeg tag it targets. Refuse
  # to build against another rather than ship filters patched onto the wrong
  # base; the fix is to wait for nixpkgs or move the pin. The overlay edits
  # files the Jellyfin patches create, so it goes last.
  postPatch = ''
    ${old.postPatch or ""}
    want=$(sed -n 's/^JELLYFIN_FFMPEG_TAG=v//p' ${overlay}/UPSTREAM.env)
    if [ "$want" != ${lib.escapeShellArg jellyfin-ffmpeg.version} ]; then
      echo "silo-ffmpeg ${version} targets jellyfin-ffmpeg $want; nixpkgs has ${jellyfin-ffmpeg.version}" >&2
      exit 1
    fi
    cp -r --no-preserve=mode ${overlay} silo-overlay
    bash silo-overlay/scripts/apply-overlay.sh "$PWD"
    rm -r silo-overlay
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    filters=$($bin/bin/ffmpeg -hide_banner -filters)
    for f in silo_tonemap silo_tonemap_cuda silo_tonemap_opencl silo_subtitles_cuda \
             tonemapx tonemap_opencl scale_opencl overlay_opencl subtitles zscale; do
      grep -qw "$f" <<<"$filters" || { echo "missing filter $f" >&2; exit 1; }
    done
    # Software tone mapping end to end on a synthetic HDR10 frame.
    $bin/bin/ffmpeg -v error -f lavfi -i testsrc2=s=320x180:d=0.1 \
      -vf "format=yuv420p10le,setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc,silo_tonemap=tonemap=bt2390" \
      -f null -
    runHook postInstallCheck
  '';

  passthru = old.passthru // {
    inherit overlay;
  };

  meta = old.meta // {
    description = "jellyfin-ffmpeg with Silo's HDR tone-mapping and GPU subtitle filters";
    homepage = "https://github.com/Silo-Server/silo-ffmpeg";
    maintainers = [ ];
  };
})
