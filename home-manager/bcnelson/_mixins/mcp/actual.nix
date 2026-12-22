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

  # Opening a budget not uploaded for 7 days makes loot-core upload the whole
  # file in the background (cloud-storage possiblyUpload). upload-user-file
  # refuses API keys with 401 "token-not-found", and on that loot-core deletes
  # its stored token, so the sync running alongside, and every later one,
  # goes out with no token and fails as "token-expired" (2026-12-21: a
  # session's writes stayed local for six hours). The web app keeps the
  # server's copy of the file current anyway, so answer that one request
  # here with a 400, which loot-core treats as a failed upload and nothing
  # more. It has to be a preload: the API captures globalThis.fetch when its
  # module loads.
  uploadGuard = pkgs.writeText "actual-mcp-upload-guard.cjs" ''
    const realFetch = globalThis.fetch;
    globalThis.fetch = function (input, init) {
      const url = typeof input === "string" ? input : input instanceof URL ? input.href : input && input.url;
      if (url && /\/sync\/upload-user-file(\?|$)/.test(url)) {
        console.error("actual-mcp: skipped a budget upload (API keys cannot upload; the web app keeps the server copy)");
        return Promise.resolve(new Response(
          JSON.stringify({ status: "error", reason: "api-key-upload-unsupported" }),
          { status: 400, headers: { "Content-Type": "application/json" } },
        ));
      }
      return realFetch.call(this, input, init);
    };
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
      export NODE_OPTIONS="--require ${stdoutGuard} --require ${uploadGuard}''${NODE_OPTIONS:+ $NODE_OPTIONS}"
      exec ${pkgs.actual-mcp}/bin/actual-mcp --enable-write "$@"
    '';
  };
in
{
  # Only for agents started in the budget workspace, not user-wide through
  # programs.mcp.servers. Every running server shares the one local copy of
  # the budget in $state, and with it one CRDT node id and merkle trie. On
  # 2026-12-21 that was 17 servers, one per open session, and their
  # disagreeing tries pushed syncs into the upload path that drops the API
  # key. Keeping the server in one directory keeps that number small.
  # Claude Code asks once before it runs a project's .mcp.json server.
  home.file."dev/scrachpad/budget/.mcp.json".text = builtins.toJSON {
    mcpServers.actual = {
      type = "stdio";
      command = "${launcher}/bin/actual-mcp-launcher";
      args = [ ];
    };
  };
}
