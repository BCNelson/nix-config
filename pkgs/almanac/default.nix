# almanac: personal knowledge graph over MCP (see README.md). One binary --
# `almanac serve | migrate | bridge | proposals | catalog` -- built from this
# crate. The sandbox needs Deno at runtime; the NixOS module passes its path.
#
# CI only deploys commits that touch watched paths (**.nix, ...), and the Rust,
# TypeScript and HTML sources here are not among them: a change to those alone
# waits for the next watched change or the daily flake bump. Ship an urgent
# fix together with a .nix change (`nixcfg explain` says whether a commit
# will deploy).
{
  lib,
  rustPlatform,
  pkg-config,
  aws-lc,
  cacert,
}: let
  cargoToml = builtins.fromTOML (builtins.readFile ./Cargo.toml);
in
  rustPlatform.buildRustPackage {
    pname = "almanac";
    inherit (cargoToml.package) version;

    # Only what cargo needs, so target/ and doc edits don't cause rebuilds.
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./Cargo.toml
        ./Cargo.lock
        ./src
        ./migrations
        ./sdk
        ./catalog
        ./web
      ];
    };

    cargoLock.lockFile = ./Cargo.lock;

    # sqlx without TLS (peer auth over the unix socket) and without query!
    # macros, so no database at build time. reqwest's rustls uses aws-lc-rs.
    nativeBuildInputs = [pkg-config];
    buildInputs = [aws-lc];

    # Unit tests only (catalog composition, validation, the generated
    # TypeScript, the fs store, chunking); the database paths run in the VM
    # test (./nixos-test.nix).
    doCheck = true;
    # Building a reqwest client (the paperless store test) loads the system
    # roots; the build sandbox has none.
    preCheck = ''
      export SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt
    '';

    meta = {
      description = "Personal knowledge graph: composable traits, hybrid search, a code sandbox and a librarian agent, over MCP";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = "almanac";
    };
  }
