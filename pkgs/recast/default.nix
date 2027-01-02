# Encodes the media library to AV1 and ends torrents by seed policy. See
# README.md; run by modules/nixos/recast.nix.
{
  buildGoModule,
  ffmpeg-full,
  lib,
  makeWrapper,
}:
buildGoModule {
  pname = "recast";
  version = "0.1.0";
  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./go.mod
      ./go.sum
      (lib.fileset.fileFilter (f: f.hasExt "go") ./.)
    ];
  };

  vendorHash = "sha256-l6NxqgyL9siaUCbO2HV7++JG7TXPbgbZemk+UyzF4U8=";
  env.CGO_ENABLED = "0";

  nativeBuildInputs = [ makeWrapper ];
  # ffmpeg-full for libvmaf: the encode's quality gate.
  nativeCheckInputs = [ ffmpeg-full ];

  postInstall = ''
    wrapProgram $out/bin/recast --prefix PATH : ${lib.makeBinPath [ ffmpeg-full ]}
  '';

  meta = {
    description = "Encodes a media library to AV1 and deletes originals once seeded";
    license = lib.licenses.mit;
    mainProgram = "recast";
    platforms = lib.platforms.linux;
  };
}
