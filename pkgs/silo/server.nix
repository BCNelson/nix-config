{
  lib,
  buildGoModule,
  fetchFromGitHub,
  fetchPnpmDeps,
  fetchurl,
  go_1_27,
  libwebp,
  makeBinaryWrapper,
  nodejs_24,
  pkg-config,
  pnpm_10,
  pnpmConfigHook,
  silo-ffmpeg,
  stdenvNoCC,
  vips,
}:
let
  pin = lib.importJSON ./server.json;
  inherit (pin) version rev;

  src = fetchFromGitHub {
    owner = "Silo-Server";
    repo = "silo-server";
    inherit rev;
    inherit (pin) hash;
  };

  # Upstream's go.mod moves to each Go patch release as it comes out, often
  # days before nixpkgs has it. Build that release from source until nixpkgs
  # catches up; then this falls back to nixpkgs' own go_1_27.
  go =
    if lib.versionAtLeast go_1_27.version pin.go.version then
      go_1_27
    else
      go_1_27.overrideAttrs {
        inherit (pin.go) version;
        src = fetchurl {
          url = "https://go.dev/dl/go${pin.go.version}.src.tar.gz";
          inherit (pin.go) hash;
        };
      };

  # The React app that web/embed.go embeds from web/dist.
  web = stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "silo-server-web";
    inherit version src;
    sourceRoot = "${src.name}/web";

    pnpmDeps = fetchPnpmDeps {
      inherit (finalAttrs) pname version src sourceRoot;
      pnpm = pnpm_10;
      fetcherVersion = 5;
      hash = pin.pnpmDepsHash;
    };

    nativeBuildInputs = [
      nodejs_24
      pnpm_10
      pnpmConfigHook
    ];

    # Vite needs a bit over 2 GB of heap for this bundle, and Node's default
    # limit on a modest builder is right about there.
    env.NODE_OPTIONS = "--max-old-space-size=4096";

    # `pnpm run build` type-checks first with a prebuilt checker that does not
    # run in the sandbox. Upstream's CI type-checks; the bundle doesn't need it.
    buildPhase = ''
      runHook preBuild
      pnpm exec vite build
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      cp -r dist "$out"
      runHook postInstall
    '';
  });
in
(buildGoModule.override { inherit go; }) {
  pname = "silo-server";
  inherit version src;
  inherit (pin) vendorHash;

  subPackages = [ "cmd/silo" ];

  nativeBuildInputs = [
    makeBinaryWrapper
    pkg-config
  ];
  # Image handling links libvips and libwebp through cgo.
  buildInputs = [
    libwebp
    vips
  ];

  # Not preBuild/postPatch: buildGoModule copies those into the vendoring
  # derivation too, which would then wait on the web bundle for nothing.
  preConfigure = ''
    rm -rf web/dist
    cp -r --no-preserve=mode ${web} web/dist
    test -f web/dist/index.html
  '';

  ldflags = [
    "-s"
    "-w"
    "-X github.com/Silo-Server/silo-server/internal/buildinfo.revisionOverride=${rev}"
    "-X github.com/Silo-Server/silo-server/internal/buildinfo.dirtyOverride=false"
    "-X github.com/Silo-Server/silo-server/internal/buildinfo.builtAtOverride=${pin.commitDate}"
  ];

  # The test suite starts PostgreSQL and Redis containers.
  doCheck = false;

  # Silo finds ffmpeg/ffprobe on PATH. A suffix, so a service can still put
  # another FFmpeg first.
  postInstall = ''
    wrapProgram "$out/bin/silo" --suffix PATH : ${lib.makeBinPath [ silo-ffmpeg ]}
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/silo" node-key generate --id 1 | grep -q '^snk1_1_'
    runHook postInstallCheck
  '';

  passthru = {
    inherit go web;
    ffmpeg = silo-ffmpeg;
    updateScript = ./update.sh;
  };

  meta = {
    description = "Self-hosted media server with Jellyfin and Audiobookshelf compatible APIs";
    homepage = "https://siloserver.org";
    license = lib.licenses.agpl3Plus;
    mainProgram = "silo";
    platforms = lib.platforms.linux;
  };
}
