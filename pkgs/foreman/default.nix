# Foreman: agent-driven workflow engine (see DESIGN.md). One binary --
# `foreman serve | migrate | validate | register | schema` -- built from the
# in-tree workspace.
{
  lib,
  rustPlatform,
}: let
  cargoToml = builtins.fromTOML (builtins.readFile ./Cargo.toml);
in
  rustPlatform.buildRustPackage {
    pname = "foreman";
    inherit (cargoToml.workspace.package) version;

    # Only what cargo needs, so target/ and doc edits don't cause rebuilds.
    # examples/ is included: foreman-core's tests validate every file in it.
    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./Cargo.toml
        ./Cargo.lock
        ./crates
        ./examples
      ];
    };

    cargoLock.lockFile = ./Cargo.lock;

    # sqlx is built without TLS (romeo uses peer auth over the unix socket)
    # and without query! macros, so neither openssl nor a database is needed.
    cargoBuildFlags = ["--workspace"];
    doCheck = true;
    cargoTestFlags = ["--workspace"];

    postInstall = ''
      mkdir -p $out/share/foreman
      cp -r examples $out/share/foreman/examples
    '';

    meta = {
      description = "Agent-driven workflow engine with light durable execution on Postgres";
      license = lib.licenses.mit;
      platforms = lib.platforms.linux;
      mainProgram = "foreman";
    };
  }
