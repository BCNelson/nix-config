# The data helper: what famd runs next to a tenant's app (as an ephemeral
# container in the app's own pod) to answer "what's in my database?".
#
# Inside the app's pod it shares the app's gVisor sandbox, volumes and
# network: SQLite's file locks and WAL shared memory are coordinated with the
# app (a reader in another sandbox would get neither), and the app's
# Postgres is on 127.0.0.1.
#
# Read-only by default, as a guard against mistakes rather than a lock: it's
# the tenant's own data, which their code can change anyway.
{pkgs}: let
  fam-data = pkgs.writeTextFile {
    name = "fam-data";
    destination = "/bin/fam-data";
    executable = true;
    text = ''
      #!/bin/sh
      # fam-data idle                         keep the container alive for later queries
      # fam-data sources <pg-port|-> <dir>... SQLite files in the volumes; Postgres on the port
      # fam-data sqlite <file>                run the query on stdin, CSV out
      # fam-data postgres <port> <db> <user>  run the query on stdin, CSV out
      set -u
      cmd=''${1:-}
      [ $# -gt 0 ] && shift
      case "$cmd" in
      idle)
        exec sleep 2147483647
        ;;
      sources)
        port=$1
        shift
        for d in "$@"; do
          find "$d" -xdev -type f -size +0 2>/dev/null | while IFS= read -r f; do
            if [ "$(head -c 15 "$f" 2>/dev/null)" = "SQLite format 3" ]; then
              printf 'sqlite\t%s\t%s\n' "$f" "$(stat -c %s "$f")"
            fi
          done
        done
        if [ "$port" != - ]; then
          dbs=$(PGCONNECT_TIMEOUT=3 psql -X -At -h 127.0.0.1 -p "$port" -U postgres -d postgres \
            -c "select datname from pg_database where not datistemplate order by 1" 2>&1)
          printf 'postgres\t%s\t%s\n' "$?" "$(echo "$dbs" | tr '\n' ',')"
        fi
        ;;
      sqlite)
        # -safe: no .shell, .system, ATTACH or extensions; -readonly: no
        # writes. Both via the command line, so the query can't undo them.
        exec timeout 30 sqlite3 -readonly -safe -bail -csv -header -nullvalue NULL "$1"
        ;;
      postgres)
        # Read-only transactions unless the query explicitly turns that off.
        PGOPTIONS='-c default_transaction_read_only=on -c statement_timeout=25s' PGCONNECT_TIMEOUT=5 \
          exec timeout 30 psql -X -q -v ON_ERROR_STOP=1 --csv -P null=NULL \
          -h 127.0.0.1 -p "$1" -d "$2" -U "$3" -f -
        ;;
      *)
        echo "fam-data: unknown command $cmd" >&2
        exit 2
        ;;
      esac
    '';
  };
in
  pkgs.dockerTools.buildLayeredImage {
    name = "fam.local/data";
    # Content-addressed, so a change rolls out as a new image name.
    tag = null;
    contents = [pkgs.busybox pkgs.sqlite pkgs.postgresql fam-data pkgs.dockerTools.fakeNss];
    extraCommands = "mkdir -m 1777 tmp";
    config.Cmd = ["fam-data" "idle"];
  }
