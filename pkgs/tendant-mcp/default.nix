{
  buildGoModule,
  lib,
}:
buildGoModule {
  pname = "tendant-mcp";
  version = "0.1.0";

  src = ./.;

  vendorHash = "sha256-hbV/kOuImCWwmxcOdg9bEM8VLrCcn0m5bF4MMmj9lSs=";

  meta = {
    description = "MCP server that sends proposals to tendant through its GraphQL API";
    license = lib.licenses.mit;
    maintainers = [];
    mainProgram = "tendant-mcp";
  };
}
