# Addresses that are never treated as hostile: CrowdSec never alerts on them
# (s02 whitelist in ./default.nix) and the third-party blocklists are filtered
# against them before import (./blocklists.py). Kept as plain data so the
# nginx allowlist and the self-service trust page can share it later.
#
# Every entry says who it is. Local and tailnet ranges are here on purpose:
# local addresses must never be blocked, whatever a rule or a list says.
{
  local = [
    "127.0.0.0/8" # loopback
    "::1/128"
    "10.0.0.0/8" # RFC 1918 private ranges (LAN, containers, wg)
    "172.16.0.0/12"
    "192.168.0.0/16"
    "fc00::/7" # IPv6 unique-local
    "fe80::/10" # IPv6 link-local
    "100.64.0.0/10" # tailnet (CGNAT range Tailscale assigns from)
    "fd7a:115c:a1e0::/48" # tailnet IPv6
  ];

  known = [
    # Home. LAN devices reach whiskey with their public IPv6 addresses, so the
    # whole delegated prefix counts as home; the IPv4 is h.b in main.tf.
    "2606:cb80:ff05:f300::/56"
    "66.118.47.137/32"

    # vor's site (vor-2's tailscale endpoint).
    "75.142.72.168/32"

    # whiskey itself: hairpinned requests to its own public names.
    "15.204.59.201/32"
    "2604:2dc0:202:300::b6a/128"

    # bcnelson's Uptime Kuma, which polls whiskey every few seconds.
    "154.12.2.90/32"
  ];
}
