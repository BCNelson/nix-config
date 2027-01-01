{ config, pkgs, lib, libx, inputs, ... }:
# The download/automation stack: HolyArrs (shows, movies, music, requests,
# subtitles, indexers) driving qBittorrent, which runs inside the AirVPN
# WireGuard namespace so torrent traffic can only leave through the tunnel.
#
# This replaced nixarr's Sonarr/Radarr/Lidarr/Prowlarr and Transmission on
# 2026-12-14. Their state is still in ${nixarr.stateDir}/{sonarr,radarr,...}
# (nothing deletes it); HolyArrs' importer takes those apps' backup zips from
# <app>/Backups/scheduled, so the old apps need not run to move over.
# Transmission's 3.6T in ${mediaDir}/torrents stays on disk, unseeded.
let
  dataDirs = config.data.dirs;
  inherit (config) nixarr;
  inherit (nixarr) mediaDir;

  wgConfig = libx.getSecret ./sensitive.nix "airdnsWGConfig";
  wgConfigText = pkgs.writeTextDir "wg.conf" wgConfig;
  # The one port AirVPN forwards to this tunnel; qBittorrent listens on it.
  peerPort = libx.getSecretWithDefault ./sensitive.nix "airdnsPeerPort" 0;

  # qBittorrent's own WebUI, reached from the host through the namespace
  # bridge. nixarr whitelists the bridge subnet (192.168.15.0/24; romeo's
  # side is 192.168.15.5) for auth bypass, so HolyArrs needs no password.
  qbitApi = "http://${config.vpnNamespaces.wg.namespaceAddress}:${toString nixarr.qbittorrent.qui.internalPort}";

  holyarrsPort = config.services.holyarrs.port;
  homepagePort = config.services.homepage-dashboard.listenPort;

  # Forward auth against authentik on whiskey (see ./authentik-forward-auth.nix;
  # the provider in nixos/whiskey/services/authentik/blueprints/arr.yaml limits
  # access to service_admins).
  withAuthentik = import ./authentik-forward-auth.nix;
  # Tailnet only. DNS for *.arr.b.nel.family points at romeo's Tailscale
  # address (main.tf), and the h.b ingress is a plain port forward that keeps
  # the client's address, so anything not from Tailscale's ranges -- the
  # internet, or a LAN client without Tailscale -- is refused before SSO runs.
  tailnetOnly = ''
    allow 100.64.0.0/10;
    allow fd7a:115c:a1e0::/48;
    deny all;
  '';
  vhostBase = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
  };
  proxyTo = port: extra: {
    proxyPass = "http://127.0.0.1:${toString port}";
    proxyWebsockets = true;
    extraConfig = ''
      proxy_buffering off;
      proxy_read_timeout 1h;
      ${extra}
    '';
  };
in
{
  imports =
    [
      inputs.nixarr.nixosModules.default
    ];

  nixpkgs.config.permittedInsecurePackages = [
    "dotnet-sdk-6.0.428"
    "aspnetcore-runtime-6.0.36"
  ];

  nixarr = {
    enable = true;

    vpn = {
      enable = true;
      wgConf = "${wgConfigText}/wg.conf";
    };

    stateDir = "${dataDirs.level4}/nixarr";
    mediaDir = "${dataDirs.level6}/media";

    # HolyArrs supports qBittorrent best: it imports its setup, uses its
    # categories (and moves them after import), sets per-Source seeding
    # goals, and reads its public address (5.1+) for the VPN check on the
    # Status page.
    qbittorrent = {
      enable = true;
      vpn.enable = true;
      inherit peerPort;
      # qui (nixarr's default UI) runs on the host at webuiPort (5252) and
      # proxies to qBittorrent's internal port in the namespace. It signs in
      # through authentik (OIDC, below), behind the arr forward auth too.
      extraConfig = {
        BitTorrent = {
          # What Transmission ran with: a deep queue, and stalled torrents
          # don't hold slots.
          "Session\\MaxActiveDownloads" = 20;
          "Session\\MaxActiveTorrents" = 200;
          "Session\\MaxActiveUploads" = 200;
          "Session\\IgnoreSlowTorrentsForQueueing" = true;
        };
      };
    };
  };

  # qBittorrent writes group-writable files, so HolyArrs (in the media group)
  # can hardlink them into the library -- fs.protected_hardlinks=1 refuses a
  # link to a file the linker cannot write -- and remove them after seeding.
  # Downloads and the library share one dataset (trove/replaceable), so a
  # link costs no space.
  systemd.services = {
    qbittorrent.serviceConfig.UMask = lib.mkForce "0002";

    # qui signs in through authentik (the qui blueprint on whiskey, which
    # lets in only service_admins), with its password form hidden. qui does
    # not start if it cannot reach the issuer; nixarr's Restart=on-failure
    # (every 5s, too slow to hit the start limit) brings it back once
    # authentik answers, and torrents keep running meanwhile.
    qui = {
      environment = {
        QUI__OIDC_ENABLED = "true";
        QUI__OIDC_ISSUER = "https://auth.nel.family/application/o/qui/";
        QUI__OIDC_CLIENT_ID = "qui";
        QUI__OIDC_CLIENT_SECRET_FILE = config.age.secrets.qui-oauth-client-secret.path;
        QUI__OIDC_REDIRECT_URL = "https://qbit.arr.b.nel.family/api/auth/oidc/callback";
        QUI__OIDC_DISABLE_BUILT_IN_LOGIN = "true";
      };
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
    };

    # qui's qBittorrent instances, declared (./qui-provision.py: matched by
    # name, added or changed; instances made in the UI are left alone).
    # Runs after every qui start and whenever this list changes. Wanted by
    # multi-user.target as well, or a switch that doesn't restart qui never
    # starts it (a new or changed unit only starts if an active unit wants
    # it).
    qui-provision = {
      description = "Declare qui's qBittorrent instances";
      wantedBy = [ "qui.service" "multi-user.target" ];
      bindsTo = [ "qui.service" ];
      after = [ "qui.service" ];
      environment = {
        QUI_BIN = lib.getExe' nixarr.qbittorrent.qui.package "qui";
        QUI_DIR = config.systemd.services.qui.environment.QUI__DATA_DIR;
        QUI_URL = "http://127.0.0.1:${toString nixarr.qbittorrent.webuiPort}";
      };
      serviceConfig = {
        Type = "oneshot";
        User = "qbittorrent";
        Group = "media";
        UMask = "0077";
        ExecStart = "${
          pkgs.writers.writePython3 "qui-provision" {
            flakeIgnore = [ "E501" ];
          } (builtins.readFile ./qui-provision.py)
        } ${
          pkgs.writeText "qui-instances.json" (builtins.toJSON {
            # qBittorrent's own WebUI through the namespace bridge; it skips
            # its password for 192.168.15.0/24, so none is stored here.
            "qBittorrent (AirVPN)".host = qbitApi;
          })
        }";
        ProtectSystem = "strict";
        ReadWritePaths = [ config.systemd.services.qui.environment.QUI__DATA_DIR ];
        ProtectHome = true;
        PrivateTmp = true;
        NoNewPrivileges = true;
      };
    };

    # The VPN namespace (vpn-confinement's wg.service) pings its endpoint 5
    # times, a second apart, and gives up. At boot DNS often isn't ready
    # within that, and the unit stayed failed until someone restarted it:
    # twice for ~8h in Nov 2026, with the torrent client (BindsTo=wg) down
    # throughout. Wait for name resolution, keep retrying, and bring the
    # client back up whenever wg is (Upholds; stopping qbittorrent by hand
    # now needs wg stopped too).
    wg = {
      wants = [ "network-online.target" "nss-lookup.target" ];
      after = [ "network-online.target" "nss-lookup.target" ];
      serviceConfig = {
        Restart = "on-failure";
        RestartSec = "30s";
      };
      unitConfig = {
        StartLimitIntervalSec = 0;
        Upholds = [ "qbittorrent.service" ];
      };
    };
  };

  ##########################################################################
  # HolyArrs (modules/nixos/holyarrs.nix)
  ##########################################################################

  age.secrets = {
    # Break-glass owner login. Day to day, sign-in goes through authentik
    # (single sign-on below); link the owner to it once from My account,
    # signed in with this password, before using it -- otherwise authentik's
    # bcnelson would arrive as a second, separate person.
    holyarrs-owner-password = {
      rekeyFile = ../../secrets/store/romeo/holyarrs_owner_password.age;
      generator.script = "alnum";
      bitwarden = {
        name = "HolyArrs owner (romeo)";
        username = "bcnelson";
        uris = [{ uri = "https://holyarrs.arr.b.nel.family"; matchType = "host"; }];
      };
    };

    # OIDC client secrets, shared with authentik on whiskey -- same rekeyFile
    # on both sides.
    holyarrs-oauth-client-secret = {
      rekeyFile = ../../secrets/store/shared/holyarrs_auth_client_secret.age;
      generator.script = "alnum";
    };
    qui-oauth-client-secret = {
      rekeyFile = ../../secrets/store/shared/qui_auth_client_secret.age;
      generator.script = "alnum";
      owner = "qbittorrent"; # qui runs as nixarr's qbittorrent user
    };
  };

  services.holyarrs = {
    enable = true;
    # Same level as the old arrs' state (snapshots + syncoid to vor).
    dataDir = "${dataDirs.level4}/holyarrs";
    extraGroups = [ "media" ];
    mediaDirs = [ mediaDir ];

    owner = {
      name = "bcnelson";
      passwordFile = config.age.secrets.holyarrs-owner-password.path;
    };

    credentials.oidc-client-secret = config.age.secrets.holyarrs-oauth-client-secret.path;

    # For Silo's HolyArrs request plugin (./services/silo.nix), which asks
    # as each requester through pkgs/holyarrs/key-for-person.patch.
    apiKeys.silo-requests.scopes = [ "all" ];

    environment = {
      HOLYARRS_ALLOWED_HOSTS = "holyarrs.arr.b.nel.family";
      HOLYARRS_TRUSTED_PROXIES = "127.0.0.1/32,::1/128";

      # Single sign-on with authentik (the holyarrs blueprint on whiskey,
      # which lets in the household, extended family and service_admins).
      # Set here, it is locked in the app's Settings.
      HOLYARRS_OIDC_ENABLED = "true";
      # authentik's issuer ends in a slash, and must match exactly.
      HOLYARRS_OIDC_ISSUER = "https://auth.nel.family/application/o/holyarrs/";
      HOLYARRS_OIDC_CLIENT_ID = "holyarrs";
      HOLYARRS_OIDC_CLIENT_SECRET_FILE = "/run/credentials/holyarrs.service/oidc-client-secret";
      HOLYARRS_OIDC_REDIRECT_URL = "https://holyarrs.arr.b.nel.family/api/v1/auth/oidc/callback";
      # Off by default: an identity with no HolyArrs account is refused ("OIDC
      # identity is not allowed to sign in"). authentik's bindings already
      # decide who gets this far, so let them join; they start with
      # new-people's perms below.
      HOLYARRS_OIDC_ALLOW_JOIN = "true";
      HOLYARRS_OIDC_GROUPS_CLAIM = "groups";
      HOLYARRS_OIDC_GROUP_ROLES = "service_admins=admin,household=member,extended_family=member";
    };

    # Through the API after every start (see the module): what the config
    # file below can't hold.
    provision.put = {
      # Members (household, extended family) can ask; an admin approves.
      "/api/v1/users/new-people".perms = [ "ask" ];
      # Nightly backups into dataDir (level4: snapshots + syncoid to vor).
      "/api/v1/backups/settings".preset = "balanced";
    };

    # Applied at every start (see the module). Paths are the ones Sonarr,
    # Radarr and Lidarr used, so the importer's titles land where they are.
    # Sources (indexers) and the Jellyfin connection hold API keys from
    # those apps' own config; bring them over with the importer.
    settings = {
      library_folders = [
        { path = "${mediaDir}/movies"; kind = "movie"; label = "Movies"; }
        { path = "${mediaDir}/tv"; kind = "show"; label = "TV"; }
        { path = "${mediaDir}/music"; kind = "music"; label = "Music"; }
      ];
      downloaders = [
        {
          name = "qBittorrent (AirVPN)";
          kind = "qbittorrent";
          url = qbitApi;
          # 192.168.15.1 is private; HolyArrs refuses local addresses unless told.
          allow_local_network = true;
        }
      ];
    };
  };

  # Indexer proxies HolyArrs can use as Sources (Jackett) or for
  # Cloudflare-protected sites (FlareSolverr, http://127.0.0.1:8191).
  services.flaresolverr.enable = true;

  services.jackett = {
    enable = true;
    dataDir = "${dataDirs.level6}/jackett";
    openFirewall = true;
  };

  ##########################################################################
  # Dashboard at arr.b.nel.family
  ##########################################################################
  services.homepage-dashboard = {
    enable = true;
    # The module default, 8082, is Frigate's internal port on romeo.
    listenPort = 8084;
    allowedHosts = "arr.b.nel.family";
    settings = {
      title = "Media";
      theme = "dark";
      color = "slate";
      headerStyle = "clean";
      layout = {
        Watch = { style = "row"; columns = 2; };
        Automation = { style = "row"; columns = 2; };
      };
    };
    widgets = [
      { resources = { cpu = true; memory = true; disk = mediaDir; }; }
    ];
    services = [
      {
        Watch = [
          {
            Silo = {
              description = "Stream the library";
              href = "https://media.nel.family/";
              icon = "mdi-filmstrip";
            };
          }
        ];
      }
      {
        Automation = [
          {
            HolyArrs = {
              description = "Shows, movies, music and requests";
              href = "https://holyarrs.arr.b.nel.family/";
              icon = "mdi-movie-search";
            };
          }
          {
            qBittorrent = {
              description = "Torrents, over the VPN";
              href = "https://qbit.arr.b.nel.family/";
              icon = "qbittorrent.svg";
            };
          }
        ];
      }
    ];
  };

  ##########################################################################
  # nginx
  ##########################################################################
  services.nginx = {
    enable = true;
    virtualHosts = {
      "holyarrs.arr.b.nel.family" = vhostBase // {
        extraConfig = ''
          client_max_body_size 0;
          ${tailnetOnly}
        '';
        # No forward auth: HolyArrs signs people in itself through authentik
        # (single sign-on), and the arr provider would keep out everyone but
        # service_admins.
        locations."/" = proxyTo holyarrsPort "";
      };

      "qbit.arr.b.nel.family" = vhostBase // {
        extraConfig = tailnetOnly;
        locations =
          withAuthentik {
            "/" = proxyTo nixarr.qbittorrent.webuiPort "";
          }
          // {
            # Opened by the authentik tile. Behind the same forward auth as
            # qui: the page calls qui's API, and a fetch can't follow the
            # outpost's redirect to authentik.
            "= /authentik-login" =
              let
                launch = import ../_mixins/sso-launch { inherit pkgs; } "qui";
              in
              launch
              // {
                extraConfig = ''
                  ${launch.extraConfig}
                  auth_request /outpost.goauthentik.io/auth/nginx;
                  error_page 401 = @goauthentik_proxy_signin;
                  auth_request_set $auth_cookie $upstream_http_set_cookie;
                  add_header Set-Cookie $auth_cookie;
                '';
              };
            # qui answers /favicon.ico with its app page (HTML); its icon is
            # /favicon.png. Outside the auth gate, like the other icon paths
            # (./favicon).
            "= /favicon.ico".proxyPass = "http://127.0.0.1:${toString nixarr.qbittorrent.webuiPort}/favicon.png";
          };
      };

      # No /api bypass here: homepage's /api is the proxy that calls the apps
      # with their keys, so it has to stay behind SSO.
      "arr.b.nel.family" = vhostBase // {
        extraConfig = tailnetOnly;
        locations = withAuthentik {
          "/" = proxyTo homepagePort "";
        };
      };
    };
  };
}
