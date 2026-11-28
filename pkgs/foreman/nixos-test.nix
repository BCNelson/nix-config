# M0 VM test: the packaged binary against a real PostgreSQL 18 (the schema
# uses uuidv7(), new in 18) with peer auth over the unix socket, exactly as
# romeo will run it.
#
# Covers: migrations on first start, /healthz + /readyz, a restart being a
# no-op for migrations, `validate` rejecting a bad file, and `register`
# versioning (unchanged spec keeps its version, an edit bumps it).
#
# Run with: nix build .#foreman-test -L   (needs KVM)
{
  testers,
  foreman,
}:
testers.runNixOSTest {
  name = "foreman";

  # The real module (modules/nixos/foreman.nix), so this test and romeo run
  # the same unit. The checks module provides services.bcnelson.checks.
  nodes.machine = {pkgs, ...}: {
    imports = [../../modules/nixos/foreman.nix ../../modules/nixos/checks];
    services = {
      postgresql = {
        enable = true;
        package = pkgs.postgresql_18;
      };
      bcnelson.foreman = {
        enable = true;
        package = foreman;
        backup.dir = "/var/backup/foreman";
      };
      # The checks module writes its results for node-exporter's textfile
      # collector, and asserts that it is enabled.
      prometheus.exporters.node.enable = true;
    };
    environment.systemPackages = [pkgs.curl];
  };

  testScript = ''
    machine.wait_for_unit("foreman.service")
    machine.wait_for_open_port(8470)

    machine.succeed("curl -fsS http://127.0.0.1:8470/healthz | grep -x ok")
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8470/readyz | grep -x ready")
    machine.succeed("curl -fsS http://127.0.0.1:8470/api/v1/version | grep -q foreman")

    # Schema landed, and the queue's NOTIFY trigger exists.
    machine.succeed("sudo -u foreman psql -d foreman -tAc 'SELECT count(*) FROM _sqlx_migrations WHERE success' | grep -x 1")
    machine.succeed("sudo -u foreman psql -d foreman -tAc \"SELECT tgname FROM pg_trigger WHERE tgname = 'tasks_notify'\" | grep -x tasks_notify")

    # A restart re-runs migrations as a no-op.
    machine.systemctl("restart foreman.service")
    machine.wait_for_open_port(8470)
    machine.wait_until_succeeds("curl -fsS http://127.0.0.1:8470/readyz | grep -x ready")

    examples = "${foreman}/share/foreman/examples"
    machine.succeed(f"foreman validate {examples}/*.yaml")
    machine.succeed("printf 'name: x\\nsteps:\\n  - {id: a, kind: x.y, needs: [b]}\\n' > /tmp/bad.yaml")
    out = machine.fail("foreman validate /tmp/bad.yaml")
    assert "unknown step `b`" in out, out

    # Register: first time v1, unchanged stays v1, an edit becomes v2.
    out = machine.succeed(f"sudo -u foreman foreman register {examples}/hello.yaml")
    assert "hello: registered v1" in out, out
    out = machine.succeed(f"sudo -u foreman foreman register {examples}/hello.yaml")
    assert "hello: unchanged v1" in out, out
    machine.succeed(f"sed 's/hello from foreman/hi again/' {examples}/hello.yaml > /tmp/hello.yaml")
    out = machine.succeed("sudo -u foreman foreman register /tmp/hello.yaml")
    assert "hello: registered v2" in out, out

    # The backup unit dumps a restorable archive, and the health check passes.
    machine.succeed("systemctl start foreman-db-backup.service")
    machine.succeed("pg_restore --list /var/backup/foreman/foreman-*.dump | grep -q 'TABLE public workflows'")
    machine.succeed("systemctl start check-foreman.service")
  '';
}
