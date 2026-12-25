# Feed authentik's failed logins to CrowdSec (roles/crowdsec).
#
# nginx can't see a wrong password at auth.nel.family: the flow executor
# answers 200 either way. authentik itself logs every event it records as JSON
# to its journal, e.g.
#
#   authentik[…]: {"action": "login_failed", "client_ip": "…", "context":
#     {"username": "…", …}, "event": "Created Event", …}
#
# client_ip is the connecting address (authentik ignores a client-supplied
# X-Forwarded-For; tested 2026-12-25), so it is safe to ban on. A wrong
# password for a user that doesn't exist logs the same event (the
# identification stage pretends every user exists), so sprays across invented
# usernames show up too.
#
# This is on top of the reputation policy in authentik itself
# (authentik/blueprints/05-login-reputation.yaml), which only refuses the
# login flow to that IP; a CrowdSec ban drops it at the firewall, for every
# service, on every host that shares the decision list.
_: {
  services.crowdsec.settings = {
    acquisitions = [
      {
        source = "journalctl";
        journalctl_filter = ["_SYSTEMD_UNIT=authentik.service"];
        labels.type = "syslog";
      }
    ];

    # s01: the hub's syslog parser (s00) has already split off the
    # "authentik[pid]:" prefix into evt.Parsed.program / message. The cheap
    # substring test runs first: authentik logs every request as JSON, and
    # only a handful of lines a day are failed logins.
    parsers.s01Parse = [
      {
        name = "nelfamily/authentik-logs";
        description = "Failed logins recorded by authentik";
        filter = ''evt.Parsed.program == "authentik" && evt.Parsed.message contains "\"login_failed\"" && UnmarshalJSON(evt.Parsed.message, evt.Unmarshaled, "authentik") in ["", nil]'';
        onsuccess = "next_stage";
        nodes = [
          {
            filter = ''evt.Unmarshaled.authentik.action == "login_failed" && evt.Unmarshaled.authentik.event == "Created Event"'';
            statics = [
              {
                meta = "log_type";
                value = "authentik_failed_auth";
              }
              {
                meta = "service";
                value = "authentik";
              }
              {
                meta = "source_ip";
                expression = "evt.Unmarshaled.authentik.client_ip";
              }
              {
                meta = "username";
                expression = "evt.Unmarshaled.authentik.context.username";
              }
            ];
          }
        ];
      }
    ];

    scenarios = [
      # Guessing one account: 10 failures in quick succession (each leaks out
      # after a minute). The 2026-11-05 spray ran at ~26 a minute.
      {
        type = "leaky";
        name = "nelfamily/authentik-bf";
        description = "Repeated failed authentik logins from one IP";
        filter = ''evt.Meta.log_type == "authentik_failed_auth"'';
        groupby = "evt.Meta.source_ip";
        capacity = 9;
        leakspeed = "1m";
        blackhole = "5m";
        labels = {
          remediation = true;
          classification = ["attack.T1110.001"]; # password guessing
          spoofable = 0;
          confidence = 3;
        };
      }
      # Spraying: failures against 4 different usernames from one IP within
      # ~40 minutes (only distinct usernames fill the bucket). A person
      # mistyping their own name doesn't get there; the 2026-11-05 run cycled
      # through admin, nelson, owner, home, me, ... within seconds.
      {
        type = "leaky";
        name = "nelfamily/authentik-spray";
        description = "Failed authentik logins for several usernames from one IP";
        filter = ''evt.Meta.log_type == "authentik_failed_auth"'';
        groupby = "evt.Meta.source_ip";
        distinct = "evt.Meta.username";
        capacity = 3;
        leakspeed = "10m";
        blackhole = "15m";
        labels = {
          remediation = true;
          classification = ["attack.T1110.003"]; # password spraying
          spoofable = 0;
          confidence = 3;
        };
      }
    ];
  };
}
