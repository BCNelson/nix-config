# Our own CrowdSec scenarios, beside the hub collections in ./default.nix.
# They all start simulated (see `simulation` there); promote one by adding its
# name to settings.simulation.exclusions.
#
# Fields come from the hub's nginx parser: evt.Meta.http_path is the request
# path *with* its query string, http_status and http_verb are strings,
# source_ip is the peer nginx saw.
let
  http = ''evt.Meta.log_type == "http_access-log"'';
  labels = classification: {
    remediation = true;
    inherit classification;
    spoofable = 0;
    confidence = 3;
  };
in [
  # One request for a path no app of ours has is enough: these are only ever
  # asked for by scanners (the Nuclei run on 2026-11-05 asked for /nuclei.svg;
  # WordPress and .env/.git probes arrive daily). The hub's
  # http-sensitive-files only counts 404s, and nginx answers these with 444
  # (no response, see roles/server/nginx-hardening.nix), so it would miss them.
  # /.git only at the root: Forgejo serves /<owner>/<repo>.git/... legitimately.
  {
    type = "trigger";
    name = "nelfamily/scanner-paths";
    description = "Request for a path only vulnerability scanners ask for";
    filter = ''${http} && evt.Meta.http_path matches "^/(\\.env|\\.git(/|$)|wp-admin|wp-login\\.php|wp-content|wp-includes|xmlrpc\\.php|phpmyadmin|pma|nuclei\\.svg)|/vendor/phpunit/"'';
    groupby = "evt.Meta.source_ip";
    blackhole = "5m";
    labels = labels ["attack.T1595.003"]; # active scanning: wordlist scanning
  }

  # Grafana answers a wrong password with 401 on POST /login.
  {
    type = "leaky";
    name = "nelfamily/grafana-bf";
    description = "Repeated failed Grafana logins";
    filter = ''${http} && evt.Meta.http_verb == "POST" && evt.Meta.http_path matches "^/login(\\?|$)" && evt.Meta.http_status == "401"'';
    groupby = "evt.Meta.source_ip";
    capacity = 5;
    leakspeed = "1m";
    blackhole = "5m";
    labels = labels ["attack.T1110"]; # brute force
  }

  # Forgejo re-renders the login form (200) on a wrong password and redirects
  # (303) on success.
  {
    type = "leaky";
    name = "nelfamily/forgejo-bf";
    description = "Repeated failed Forgejo web logins";
    filter = ''${http} && evt.Meta.http_verb == "POST" && evt.Meta.http_path matches "^/user/login(\\?|$)" && evt.Meta.http_status == "200"'';
    groupby = "evt.Meta.source_ip";
    capacity = 5;
    leakspeed = "1m";
    blackhole = "5m";
    labels = labels ["attack.T1110"];
  }

  # vaultwarden answers a wrong master password with 400 on the token
  # endpoint. Clients also refresh tokens there, and a stale refresh token is
  # a 400 too, so the bucket is roomier than the others.
  {
    type = "leaky";
    name = "nelfamily/vaultwarden-bf";
    description = "Repeated failed vaultwarden logins";
    filter = ''${http} && evt.Meta.http_verb == "POST" && evt.Meta.http_path matches "^/identity/connect/token(\\?|$)" && evt.Meta.http_status == "400"'';
    groupby = "evt.Meta.source_ip";
    capacity = 10;
    leakspeed = "1m";
    blackhole = "5m";
    labels = labels ["attack.T1110"];
  }
]
