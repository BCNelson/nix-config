# A ccache that Nix builds can use, for the Chromium tango runs
# (nixos/_mixins/hardware/h96-max-m9/chromium-hybrid.nix): a full Chromium
# build is hours, while a point release or a dependency bump mostly hits the
# cache. The Chromium derivation runs its compiles through ccache only when
# this directory is present and writable in the sandbox, so a builder without
# this module still builds it, just from scratch.
#
# World-writable on purpose: with auto-allocate-uids (romeo) every build runs
# as a different uid outside the nixbld group, so the NixOS ccache module's
# root:nixbld 0770 directory is visible but read-only to them, and ccache
# then silently does nothing. The cost: any local account could write into
# the cache and so, in principle, into what later builds compile. The output
# is otherwise unaffected -- entries are keyed on preprocessed source,
# compiler and flags. Stats: `CCACHE_DIR=/var/cache/ccache ccache -s`.
{ pkgs, ... }:
{
  systemd.tmpfiles.rules = [ "d /var/cache/ccache 0777 root root -" ];
  nix.settings.extra-sandbox-paths = [ "/var/cache/ccache" ];
  environment.systemPackages = [ pkgs.ccache ];
}
