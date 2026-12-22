{ pkgs, ... }:

# The Personal Firefox profile reaches the home tailnet on a machine whose
# system Tailscale is on another (work) tailnet. The profile decides the
# tailnet: Personal goes through sidetail's home slot, every other profile
# keeps the system network and so the work tailnet.
#
# Only tailnet destinations touch the proxy; everything else in Personal
# connects directly, as before. The proxy does the name lookups (remote DNS),
# so home names never reach the work resolver, and a name resolved by tsnet
# that is not on the tailnet would still be dialed from this machine's own
# network rather than over the tailnet -- the slot has no exit node.
#
# *.b.nel.family resolves publicly to 100.x tailnet addresses (main.tf), which
# tsnet then routes over the home tailnet. Names that exist only in romeo's
# split-horizon unbound do not resolve this way: tsnet asks this machine's
# resolver for anything MagicDNS does not know.
let
  socksAddr = "127.0.0.1:1055";

  # No "; DIRECT" fallback on purpose: with the proxy down, a home name
  # sent direct would resolve through the work network and a 100.x address
  # would land on the *work* tailnet, which reuses the same range.
  pac = pkgs.writeText "home-tailnet.pac" ''
    function FindProxyForURL(url, host) {
      host = host.toLowerCase();
      if (host == "localhost") return "DIRECT";
      if (/^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\./.test(host) || // 100.64.0.0/10
          shExpMatch(host, "fd7a:115c:a1e0:*") ||                         // Tailscale IPv6
          dnsDomainIs(host, ".ts.net") ||
          dnsDomainIs(host, ".b.nel.family") ||
          isPlainHostName(host))                                          // MagicDNS short names
        return "SOCKS5 ${socksAddr}";
      return "DIRECT";
    }
  '';
in
{
  # The slot "default" is the one logged into the home tailnet.
  services.sidetail.socks5.default = socksAddr;

  programs.firefox.profiles.personal.settings = {
    "network.proxy.type" = 2; # automatic proxy configuration (PAC)
    "network.proxy.autoconfig_url" = "file://${pac}";
    "network.proxy.socks5_remote_dns" = true;
  };
}
