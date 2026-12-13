# almanac: the personal knowledge graph (pkgs/almanac, module
# modules/nixos/almanac.nix), LAN + tailnet only:
#   https://almanac.h.b.nel.family/      web UI, behind authentik forward auth
#   https://almanac.h.b.nel.family/mcp   MCP for agents, behind a bearer token
#
# Agents reach it through `almanac bridge` (home-manager/bcnelson/_mixins/mcp/
# almanac.nix), which reads the same token from the workstation's agenix copy
# (nixos/_mixins/roles/almanac-token.nix).
#
# Embeddings come from the local Ollama (nomic-embed-text, already resident
# for openclaw). The librarian (ask/remember only; every other tool skips the
# model) runs gemma4:12b through Bifrost with a local-only key: gemma is
# already held on the B580 for openclaw, so the librarian costs no extra VRAM
# and never evicts it. Swap the model here once the eval set exists.
{config, ...}: let
  host = "almanac.h.b.nel.family";
  withAuthentik = import ../authentik-forward-auth.nix;
in {
  # Shared with the workstations (same rekeyFile on both sides).
  age.secrets.almanac-token = {
    rekeyFile = ../../../secrets/store/shared/almanac_token.age;
    generator.script = "alnum";
  };

  # API token of a paperless-ngx user that can view, add and change documents
  # (Paperless: Profile -> API Auth Token). Hand-entered: there is no
  # generator, so romeo does not evaluate until it has been created with
  # `agenix edit` and rekeyed.
  age.secrets.almanac-paperless-token.rekeyFile = ./secrets/almanac_paperless_token.age;

  services.bcnelson.almanac = {
    enable = true;
    inherit host;
    # The web UI goes through authentik (the shared "arr" forward_domain
    # provider: service_admins); its user name reaches almanac as the actor.
    forwardAuthUser = "$authentik_username";
    tokenFile = config.age.secrets.almanac-token.path;
    llm = {
      url = "http://127.0.0.1:8098";
      keyFile = config.age-template.files.llm-vk-almanac.path;
      model = "gemma4:12b";
      # gemma4 thinks by default; off is several times faster (as in tendant.nix).
      extra.reasoning_effort = "none";
    };
    # Documents. Paperless keeps what belongs there (scans to OCR, records
    # worth its heavy backup and relocation), linked rather than copied;
    # `files` holds the rest (manuals, spec sheets) as plain files on level4,
    # snapshotted and replicated with that level's policy. Uploads go to
    # `files` unless the caller picks a store.
    stores = {
      files = {
        kind = "fs";
        dir = "${config.data.dirs.level4}/almanac/documents";
      };
      paperless = {
        kind = "paperless";
        # The container publishes on loopback (docker-services/defs/paperless.nix).
        url = "http://127.0.0.1:8000";
        publicUrl = "https://docs.h.b.nel.family";
        tokenFile = config.age.secrets.almanac-paperless-token.path;
      };
    };
    defaultStore = "files";
    # The cluster's dataset is excluded from borg; per-app dumps in level2 are
    # what gets backed up (same as foreman, tendant, linkwarden).
    backup.dir = "${config.data.dirs.level2}/almanac/db-dumps";
  };

  systemd.services.almanac = {
    after = ["bifrost.service"];
    wants = ["bifrost.service"];
  };

  # Gate "/" (web UI and /api) with authentik; /mcp keeps its bearer token.
  services.nginx.virtualHosts.${host}.locations = withAuthentik {
    "/".extraConfig = ''
      auth_request_set $authentik_username $upstream_http_x_authentik_username;
    '';
  };
}
