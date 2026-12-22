{ pkgs, ... }:
let
  serverUrl = "https://budget.h.b.nel.family";

  # Declared by ../../../../nixos/_mixins/roles/actual-mcp-api-key.nix.
  # Hardcoded because home-manager cannot see the system's config.age.secrets;
  # this is agenix's default secretsDir.
  keyFile = "/run/agenix/actual-mcp-api-key";

  # stdout is the MCP JSON-RPC channel, but @actual-app/api logs its progress
  # ("[Breadcrumb] ...", "Syncing since ...") with console.log/info, which
  # lands in the middle of it. The MCP SDK writes with process.stdout.write,
  # so moving console output to stderr leaves stdout to the protocol.
  stdoutGuard = pkgs.writeText "actual-mcp-stdout-guard.cjs" ''
    for (const k of ["log", "info", "debug"]) console[k] = console.error;
  '';

  # actual-mcp takes an Actual API key through ACTUAL_SESSION_TOKEN: the
  # server accepts `actual_...` keys wherever it accepts a session token
  # (X-ACTUAL-TOKEN), and @actual-app/api >= 26.12 passes the value through.
  #
  # The budget is found from the key rather than pinned here. A key is scoped
  # to the budgets it was created for and /sync/list-user-files only returns
  # those, so with a one-budget key the first entry is the budget. actual-mcp's
  # own fallback picks the right file but passes its *file* id to
  # downloadBudget, which wants the *sync* (group) id, so resolve that here.
  launcher = pkgs.writeShellApplication {
    name = "actual-mcp-launcher";
    runtimeInputs = [ pkgs.coreutils pkgs.curl pkgs.jq ];
    text = ''
      if [ ! -r ${keyFile} ]; then
        echo "actual-mcp: ${keyFile} is missing; this host has no Actual API key (see nixos/_mixins/roles/actual-mcp-api-key.nix)" >&2
        exit 1
      fi
      ACTUAL_SESSION_TOKEN="$(tr -d '\n' < ${keyFile})"
      export ACTUAL_SESSION_TOKEN
      export ACTUAL_SERVER_URL="${serverUrl}"

      if [ -z "''${ACTUAL_BUDGET_SYNC_ID:-}" ]; then
        ACTUAL_BUDGET_SYNC_ID="$(
          curl -fsS --max-time 20 -H @- "$ACTUAL_SERVER_URL/sync/list-user-files" \
            <<<"X-ACTUAL-TOKEN: $ACTUAL_SESSION_TOKEN" \
            | jq -er '[.data[] | select(.deleted == 0)][0].groupId'
        )" || {
          echo "actual-mcp: could not list budgets on $ACTUAL_SERVER_URL with the API key (revoked, or no budget in scope?)" >&2
          exit 1
        }
        export ACTUAL_BUDGET_SYNC_ID
      fi

      # The API client keeps a full local copy of the budget here.
      state="''${XDG_STATE_HOME:-$HOME/.local/state}/actual-mcp"
      (umask 077; mkdir -p "$state")
      export ACTUAL_DATA_DIR="$state"

      # MCP clients keep little or none of a server's stderr (Claude Code logs
      # only its first line), and that is where @actual-app/api reports sync
      # failures, so keep a copy. Start over past 5 MiB rather than rotate.
      log="$state/actual-mcp.log"
      if [ -f "$log" ] && [ "$(stat -c %s "$log")" -gt 5242880 ]; then
        : > "$log"
      fi
      echo "=== $(date -Is) pid $$ started" >> "$log"
      exec 2> >(tee -a "$log" >&2)

      # Write tools on: agents may create and edit transactions, categories,
      # payees, rules and budget amounts.
      export NODE_OPTIONS="--require ${stdoutGuard}''${NODE_OPTIONS:+ $NODE_OPTIONS}"
      exec ${pkgs.actual-mcp}/bin/actual-mcp --enable-write "$@"
    '';
  };
in
{
  programs.mcp.servers.actual = {
    command = "${launcher}/bin/actual-mcp-launcher";
    # First start downloads the whole budget.
    startup_timeout_sec = 60;
  };
}
