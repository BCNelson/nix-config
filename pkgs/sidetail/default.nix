{
  buildGoModule,
  go_1_27,
  lib,
}:
# A userspace (tsnet) node per tailnet login, beside the system Tailscale:
# Tailscale SSH (herdr-core's --via transport) and a SOCKS5 proxy per slot.
# See home-manager/bcnelson/_mixins/sidetail.nix.
#
# Go 1.27 because tailscale.com (tsnet) needs it; nixpkgs' own tailscale is
# built with the same toolchain.
(buildGoModule.override { go = go_1_27; }) {
  pname = "sidetail";
  version = "0.2.0";

  src = ./.;

  vendorHash = "sha256-t8jPOWOVGmrLuDNVA8onRCryhpOrj4x7d14AksGqto0=";

  # Strip symbols: tsnet pulls in most of tailscaled, so this halves the size.
  ldflags = [ "-s" "-w" ];

  # The old name, so `hc machine add --via 'hc-tailscale ssh ...'` entries
  # saved in herdr-core before the rename keep working.
  postInstall = ''
    ln -s sidetail $out/bin/hc-tailscale
  '';

  meta = {
    description = "Reach a second tailnet from a userspace tsnet node: Tailscale SSH and a SOCKS5 proxy, one login per slot";
    license = lib.licenses.mit;
    maintainers = [ ];
    mainProgram = "sidetail";
  };
}
