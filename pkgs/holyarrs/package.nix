{
  lib,
  buildGoModule,
  buildNpmPackage,
  fetchFromGitHub,
  fetchurl,
  go_1_27,
  nodejs_24,
}:
# HolyArrs: one app in place of Sonarr, Radarr, Lidarr, Prowlarr, Bazarr and
# Seerr (https://github.com/HolyArrs/HolyArrs).
#
# Built from source, not upstream's release binary, to carry
# ./key-for-person.patch. Built like deploy/Dockerfile: the web app with npm,
# then one static Go program (CGO_ENABLED=0) that embeds it.
#
# The patch lets the owner's API key (the Silo plugin's) act for a person
# named by their OIDC subject: ask as them (a header), and make or update
# a member's account before they ever sign in (PUT /api/v1/users/oidc:
# <subject>; the owner and admins are left alone), so nobody needs to sign in
# to HolyArrs at all.
#
# TODO(holyarrs#2514): drop ./key-for-person.patch once upstream closes
# https://github.com/HolyArrs/HolyArrs/issues/2514 with an implementation (an
# API key asking for the media-server person who asked). Switch the Silo
# plugin (pkgs/silo-holyarrs) to upstream's way; making people ahead of
# sign-in is not part of #2514, so check whether upstream covers it too
# before dropping that half. Go back to the release binary (git log this
# file for the old package.nix and update.sh) if nothing else is patched.
# ./update.sh reminds you while the issue is open.
let
  pin = lib.importJSON ./source.json;
  inherit (pin) version;

  src = fetchFromGitHub {
    owner = "HolyArrs";
    repo = "HolyArrs";
    tag = version;
    inherit (pin) hash;
  };

  # go.mod names a Go patch release, often before nixpkgs has it. Build that
  # release until nixpkgs catches up. Same pin as pkgs/silo, so on the same
  # version both share one Go.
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

  # The web app that app/frontend/embed.go embeds from dist. From the
  # unpatched source: the patch is server-only, so the bundle is the same
  # as upstream's.
  web = buildNpmPackage {
    pname = "holyarrs-web";
    inherit version src;
    sourceRoot = "${src.name}/app/frontend";
    nodejs = nodejs_24;
    inherit (pin) npmDepsHash;
    # As upstream: no install scripts (Playwright would fetch browsers).
    npmFlags = [ "--ignore-scripts" ];
    # `npm run build` vendors hls.js, packs the languages, runs Vite, checks
    # the words and makes the brotli copies the server serves.
    installPhase = ''
      runHook preInstall
      test -f dist/index.html
      cp -r dist "$out"
      runHook postInstall
    '';
  };
in
(buildGoModule.override { inherit go; }) {
  pname = "holyarrs";
  inherit version src;
  inherit (pin) vendorHash;

  patches = [ ./key-for-person.patch ];

  subPackages = [ "app/backend/cmd/holyarrs" ];
  env.CGO_ENABLED = 0;
  ldflags = [
    "-s"
    "-w"
    "-X main.version=${version}"
  ];

  # Not preBuild/postPatch: buildGoModule copies those into the vendoring
  # derivation too, which would then wait on the web app for nothing.
  preConfigure = ''
    rm -rf app/frontend/dist
    cp -r --no-preserve=mode ${web} app/frontend/dist
  '';

  # The whole suite is long and upstream's CI runs it. Run the patch's own
  # test, so a release that breaks it fails here and not on romeo.
  checkPhase = ''
    runHook preCheck
    go test ./app/backend/internal/accounts/ -run '^(TestKeyActsForLinkedPerson|TestEditUserByOIDCSubject)$' -count=1
    runHook postCheck
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    # There is no -version flag; check-config runs the program without
    # starting a server or touching a config folder.
    echo 'version: 1' > "$TMPDIR/holyarrs.yaml"
    "$out/bin/holyarrs" check-config -file "$TMPDIR/holyarrs.yaml"
    runHook postInstallCheck
  '';

  passthru = {
    inherit go web;
    updateScript = ./update.sh;
  };

  meta = {
    description = "One self-hosted app for shows, movies and music (replaces the *arr stack)";
    homepage = "https://holyarrs.com";
    changelog = "https://github.com/HolyArrs/HolyArrs/releases/tag/${version}";
    license = lib.licenses.agpl3Only;
    mainProgram = "holyarrs";
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
  };
}
