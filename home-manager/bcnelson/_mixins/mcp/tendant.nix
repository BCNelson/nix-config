{ inputs, lib, pkgs, ... }:
let
  # tendant only runs GraphQL documents its own clients ship, by their sha256.
  # Look the ids up in the web client's list at the locked homefirst revision,
  # which is what romeo runs too, so a flake bump that changes a document
  # moves both sides (and one that renames it fails here, not at run time).
  documents = lib.importJSON "${inputs.homefirst}/apps/tendant/web/src/lib/gql/persisted-documents.json";
  documentId = operation:
    lib.findFirst (id: lib.hasInfix "${operation}(" documents.${id})
      (throw "tendant-mcp: homefirst's web client has no `${operation}` document any more")
      (builtins.attrNames documents);

  tendant-mcp = pkgs.writeShellScriptBin "tendant-mcp" ''
    export TENDANT_URL=https://tendant.nel.family
    export TENDANT_DOC_PROPOSE=${documentId "mutation Propose"}
    export TENDANT_DOC_PROPOSAL=${documentId "query ProposalTrace"}
    exec ${lib.getExe pkgs.tendant-mcp} "$@"
  '';
in
{
  # Lets agents send proposals to tendant (nixos/romeo/services/tendant.nix) as
  # the signed-in person. There is no key to deploy: `tendant-mcp login` signs
  # in through the browser and keeps a session in ~/.local/state/tendant-mcp,
  # good for 30 days. That session can do whatever the person can in tendant,
  # and any process running as this user can read it.
  home.packages = [ tendant-mcp ];
  programs.mcp.servers.tendant.command = "${tendant-mcp}/bin/tendant-mcp";
}
