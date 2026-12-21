# A Silo request plugin that sends Silo requests to HolyArrs as asks, each
# in the requester's own HolyArrs name (see cmd/silo-requests-holyarrs/main.go).
# It needs the HolyArrs patch in pkgs/holyarrs (key-for-person.patch) until
# HolyArrs#2514 lands. Installed by services.silo.provision.uploadedPlugins.
#
# Static (CGO off): Silo runs plugins as plain child processes.
{
  buildGoModule,
  lib,
}:
let
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      ./cmd
    ];
  };
  # Silo uploads a plugin again only when the installed version differs, so
  # every change to the source gets its own version: the source's store hash
  # as a semver pre-release ("b" first, since an all-digit one may not start
  # with 0).
  build = "b" + builtins.substring 11 10 (builtins.unsafeDiscardStringContext "${src}");
in
buildGoModule (finalAttrs: {
  pname = "silo-requests-holyarrs";
  version = "0.2.0-${build}";
  inherit src;

  vendorHash = "sha256-qTnYkgHfCvuBFImfOPl4XWv4g85YVUr7ZsaPVNkPda0=";

  env.CGO_ENABLED = "0";
  ldflags = [
    "-s"
    "-w"
    "-X main.version=${finalAttrs.version}"
  ];

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    # The SDK validates the embedded manifest when asked for it.
    $out/bin/silo-requests-holyarrs manifest | grep -q '"version": *"${finalAttrs.version}"'
    runHook postInstallCheck
  '';

  meta = {
    description = "Silo request plugin: Silo requests become HolyArrs asks in the requester's name";
    license = lib.licenses.mit;
    mainProgram = "silo-requests-holyarrs";
    platforms = lib.platforms.linux;
  };
})
