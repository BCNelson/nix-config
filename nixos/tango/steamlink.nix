# Steam Link: Valve's Remote Play client, streaming games from a PC running
# Steam (sierra) to the TV. Packaged from Valve's Raspberry Pi arm64 build;
# see pkgs/steamlink/package.nix and docs/steamlink.md.
{ pkgs, ... }:
{
  environment.systemPackages = [ pkgs.steamlink ];

  # Controller access (Steam Controller, DualSense, Xbox pads over hidraw) for
  # the logged-in seat user, instead of Valve's rules file, which wants a
  # plugdev group NixOS doesn't have. uinput and the input group come from the
  # Bigscreen role.
  hardware.steam-hardware.enable = true;

  # Steam Link allocates its video frames itself, from a dma-heap it looks up
  # by the Raspberry Pi's names: vidbuf_cached, linux,cma, then reserved. Our
  # kernel builds the heaps as modules and nothing loads them, so there was no
  # /dev/dma_heap at all; Steam Link failed to create its Wayland video output
  # and then crashed tearing it down ("Failed to create dmbauf control"). The
  # CMA heap registers the kernel's default CMA area as `reserved`.
  boot.kernelModules = [ "cma_heap" ];

  # The heap nodes are root-only (0600). Give the seat user access through
  # logind's uaccess, which has to be tagged before 73-seat-late.rules -- hence
  # a 70- rules file rather than services.udev.extraRules (99-local.rules).
  services.udev.packages = [
    (pkgs.writeTextDir "lib/udev/rules.d/70-dma-heap-uaccess.rules" ''
      SUBSYSTEM=="dma_heap", KERNEL=="reserved", TAG+="uaccess"
    '')
  ];

  # The default CMA area is 32 MB (CONFIG_CMA_SIZE_MBYTES). With a 1080p
  # stream up it was down to 1.3 MB free, too tight for a resolution change.
  # CMA pages still serve movable allocations while unused, so a bigger area
  # costs little.
  boot.kernelParams = [ "cma=256M" ];
}
