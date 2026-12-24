{
  buildGoModule,
  lib,
}:
buildGoModule {
  pname = "fam";
  version = "0.1.0";

  src = ./.;

  vendorHash = "sha256-pd2YAEybziWe7RUe96q71jTvtLd3NVfXlRyGpPPePiE=";

  env.CGO_ENABLED = 0;

  subPackages = ["cmd/fam-controller"];

  meta = {
    description = "Family cluster: the FamilyApp controller (later famd, fam-deploy and the fam CLI)";
    license = lib.licenses.mit;
    maintainers = [];
    mainProgram = "fam-controller";
  };
}
