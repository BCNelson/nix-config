# Foreman: agent-driven workflow engine (see DESIGN.md). One binary --
# `foreman serve | migrate | validate | register | schema` -- built from the
# in-tree workspace.
{
  lib,
  rustPlatform,
  pkg-config,
  aws-lc,
  git,
  postgresql_18,
  procps,
  cacert,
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
    # and without query! macros, so no database is needed to build. reqwest's
    # rustls uses aws-lc-rs; nixpkgs builds aws-lc-sys against the system
    # library.
    nativeBuildInputs = [pkg-config];
    buildInputs = [aws-lc];
    # The integration suites (engine, worker steps, API/OIDC/MCP, SDK) run
    # against a throwaway PostgreSQL started for the check phase.
    nativeCheckInputs = [git postgresql_18 procps cacert];
    preCheck = ''
      export PGDATA=$TMPDIR/pg PGHOST=$TMPDIR/pgsock
      mkdir -p $PGHOST
      initdb -A trust -U postgres >/dev/null
      pg_ctl -o "-k $PGHOST -c listen_addresses= -c max_connections=500 -c fsync=off" -l $TMPDIR/pg.log start
      createdb -h $PGHOST -U postgres foreman_test
      export FOREMAN_TEST_DATABASE_URL="postgres:///foreman_test?host=$PGHOST&user=postgres"
      export HOME=$TMPDIR
      # reqwest's rustls reads the system roots; the sandbox has none.
      export SSL_CERT_FILE=${cacert}/etc/ssl/certs/ca-bundle.crt
    '';
    postCheck = ''
      pg_ctl stop -m fast
    '';
    cargoBuildFlags = ["--workspace"];
    doCheck = true;
    cargoTestFlags = ["--workspace"];
    # Test binaries in debug: release + thin LTO made each one take 15+
    # minutes to link on romeo, and only the shipped binary needs it.
    checkType = "debug";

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
