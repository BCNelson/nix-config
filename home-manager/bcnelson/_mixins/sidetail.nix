{ config, lib, pkgs, ... }:

# sidetail (pkgs/sidetail): userspace tsnet nodes on tailnets this machine's
# own tailscaled is not on -- a work laptop's system Tailscale belongs to the
# work tailnet -- without touching the system tailscaled, its routes or DNS.
#
# A "slot" is one node, with its own login and therefore its own tailnet. The
# default slot is `default`; `--slot work` is another login:
#
#   sidetail login                         # once per slot; prints a URL
#   sidetail --slot work login
#   sidetail slots                         # what is logged in where
#
# Through a slot:
#   - Tailscale SSH: `sidetail ssh user@host cmd`, herdr-core's --via
#     transport (see ./herdr/hc.nix).
#   - SOCKS5: services.sidetail.socks5.<slot> = "127.0.0.1:PORT" serves a
#     proxy into that slot (see ./firefox-home-tailnet.nix).
#
# The nodes live in one user daemon rather than in each client. hc runs its
# --via command many times, sometimes concurrently; two processes booting tsnet
# from one state dir share a node key and knock each other off, and each would
# pay a cold control/DERP start. The daemon brings up every slot on disk at
# start and creates new ones on `login`.
#
# Devices show up as <machine>-sidetail[-<slot>] owned by whoever logged in,
# so the tailnet's policy treats them like that user's other devices. Slots
# from before the rename keep their <machine>-hc[-<slot>] names (redo-3-hc):
# the daemon moves ~/.local/state/hc-tailscale/* into ~/.local/state/sidetail
# on first start and pins each one to its old name.
let
  cfg = config.services.sidetail;
in
{
  options.services.sidetail.socks5 = lib.mkOption {
    type = lib.types.attrsOf lib.types.str;
    default = { };
    example = { default = "127.0.0.1:1055"; };
    description = ''
      SOCKS5 proxies to serve, slot name to loopback HOST:PORT. No
      authentication (Firefox cannot send SOCKS5 credentials), so every local
      user can dial into that slot's tailnet as this node; the daemon refuses
      non-loopback addresses.
    '';
  };

  config = {
    # The package also installs `hc-tailscale`, for --via entries saved in
    # herdr-core before the rename.
    home.packages = [ pkgs.sidetail ];

    systemd.user.services.sidetail = {
      Unit.Description = "sidetail: userspace Tailscale nodes for other tailnets";
      Service = {
        ExecStart = lib.escapeShellArgs ([ (lib.getExe pkgs.sidetail) "serve" ]
          ++ lib.concatLists (lib.mapAttrsToList (slot: addr: [ "--socks5" "${slot}=${addr}" ]) cfg.socks5));
        # ~/.local/state/sidetail/<slot>/, handed over as STATE_DIRECTORY.
        StateDirectory = "sidetail";
        StateDirectoryMode = "0700";
        # tsnet uploads its backend logs to log.tailscale.com by default; they
        # stay in the journal instead.
        Environment = [ "TS_NO_LOGS_NO_SUPPORT=true" ];
        Restart = "on-failure";
        RestartSec = 5;
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
