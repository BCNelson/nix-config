# A ccache that Nix builds can use, for the Chromium tango runs
# (nixos/_mixins/hardware/h96-max-m9/chromium-hybrid.nix): a full Chromium
# build is hours, while a point release or a dependency bump mostly hits the
# cache. The Chromium derivation runs its compiles through ccache only when
# this directory is present and writable in the sandbox, so a builder without
# this module still builds it, just from scratch.
#
# The cache is impure on purpose and changes nothing about the output: what
# gets compiled is keyed on the preprocessed source, compiler and flags.
# `nix-ccache --show-stats` reads it; `nix-ccache --clear` empties it.
{
  programs.ccache.enable = true; # /var/cache/ccache, root:nixbld 0770
  nix.settings.extra-sandbox-paths = [ "/var/cache/ccache" ];
}
