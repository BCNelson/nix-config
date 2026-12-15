{
  lib,
  stdenvNoCC,
  fetchurl,
}:
# HolyArrs: one app in place of Sonarr, Radarr, Lidarr, Prowlarr, Bazarr and
# Seerr (https://github.com/HolyArrs/HolyArrs).
#
# This is upstream's release binary, not a source build. Upstream builds it
# with CGO_ENABLED=0 (deploy/Dockerfile, Makefile), so it is one static Go
# program with the web app, time zone data and unpackers embedded, and needs
# no patching. Every release publishes the bare binaries and a SHA256SUMS
# file; the hashes below match that file. ./update.sh moves the pin.
let
  version = "1.4.0";
  binaries = {
    x86_64-linux = {
      arch = "amd64";
      hash = "sha256-yZf8Z7ZMXJLx39zs7NI4Vo7I50SBPIlHtCV+mqS1/s0=";
    };
    aarch64-linux = {
      arch = "arm64";
      hash = "sha256-8akqlvfg+Qntc6KTCRo9WxJbzxy02Z07c08GvDqIL/U=";
    };
  };
  system = stdenvNoCC.hostPlatform.system;
  binary = binaries.${system} or (throw "holyarrs: no release binary for ${system}");
in
stdenvNoCC.mkDerivation {
  pname = "holyarrs";
  inherit version;

  src = fetchurl {
    url = "https://github.com/HolyArrs/HolyArrs/releases/download/${version}/holyarrs_${version}_linux_${binary.arch}";
    inherit (binary) hash;
  };

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;
  # Stripping or patching a static Go binary gains nothing.
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 "$src" "$out/bin/holyarrs"
    runHook postInstall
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

  passthru.updateScript = ./update.sh;

  meta = {
    description = "One self-hosted app for shows, movies and music (replaces the *arr stack)";
    homepage = "https://holyarrs.com";
    changelog = "https://github.com/HolyArrs/HolyArrs/releases/tag/${version}";
    license = lib.licenses.agpl3Only;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "holyarrs";
    platforms = builtins.attrNames binaries;
  };
}
