{
  buildGoModule,
  lib,
}:
buildGoModule {
  pname = "fam";
  version = "0.1.0";

  src = ./.;

  vendorHash = "sha256-9JB3WqUAps3oIJcc9oEP3fE1AJdAjI8nh0u4MHgDG1Y=";

  env.CGO_ENABLED = 0;

  subPackages = ["cmd/fam-controller" "cmd/famd" "cmd/fam-deploy"];

  meta = {
    description = "Family cluster: fam-controller (FamilyApps), famd (deploys) and fam-deploy (CI)";
    license = lib.licenses.mit;
    maintainers = [];
    mainProgram = "fam-controller";
  };
}
