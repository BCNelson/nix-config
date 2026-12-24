{
  buildGoModule,
  lib,
}:
buildGoModule (finalAttrs: {
  pname = "fam";
  version = "0.3.0";

  src = ./.;

  vendorHash = "sha256-E/qUeo2yTqUlv8vIhDutoiISvL84T8MyK/DymPfu5G0=";

  env.CGO_ENABLED = 0;
  ldflags = ["-s" "-w" "-X main.version=${finalAttrs.version}"];

  subPackages = ["cmd/fam" "cmd/fam-controller" "cmd/famd" "cmd/fam-deploy"];

  meta = {
    description = "Family cluster: fam (the CLI), fam-controller (FamilyApps), famd (deploys, sign-in, MCP) and fam-deploy (CI)";
    license = lib.licenses.mit;
    maintainers = [];
    mainProgram = "fam-controller";
  };
})
