# The fam CLI for family members' computers, cross-built for each platform;
# famd serves these at /download/fam-<os>-<arch> (.exe on Windows).
{fam}:
fam.overrideAttrs (old: {
  pname = "fam-cli-dist";
  subPackages = ["cmd/fam"];
  buildPhase = ''
    runHook preBuild
    mkdir -p $out
    for target in linux/amd64 linux/arm64 darwin/amd64 darwin/arm64 windows/amd64 windows/arm64; do
      os=''${target%/*} arch=''${target#*/} ext=
      [ "$os" = windows ] && ext=.exe
      GOOS=$os GOARCH=$arch go build -trimpath -ldflags "-s -w -X main.version=${old.version}" \
        -o "$out/fam-$os-$arch$ext" ./cmd/fam
    done
    runHook postBuild
  '';
  doCheck = false;
  installPhase = "true";
  postFixup = "";
  dontFixup = true;
  meta = old.meta // {description = "The fam CLI, built for every platform family members use";};
})
