{
  buildGoModule,
  lib,
}:
buildGoModule (finalAttrs: {
  pname = "fam";
  version = "0.1.0";

  src = ./.;

  vendorHash = "sha256-QUVVqiMyBH+l0AtEIYM8JQG7fEqazKKfZVCvCqdLkE4=";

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
