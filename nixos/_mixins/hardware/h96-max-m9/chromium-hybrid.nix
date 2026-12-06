# nixpkgs' Chromium, compiled on x86_64 for aarch64 but linked against the
# native aarch64 libraries -- the hybrid media.nix uses for FFmpeg and mpv,
# carried over to Chromium's clang/Rust toolchain.
#
# Why build Chromium at all: its V4L2 AV1 decoder is only compiled in with
# `use_av1_hw_decoder`, which upstream defaults on for ChromeOS and VA-API
# builds only, and nixpkgs' aarch64 build is V4L2 without VA-API -- so stock
# Chromium has no hardware AV1 on this box. Arch Linux ARM and Debian arm64
# set the flag by hand for the same reason. See docs/rk3576-av1.md.
#
# Why not plain pkgsCross: that cross-builds the whole library tree (GTK,
# NSS, Mesa, ...), none of which is in any cache. Here only Chromium itself
# and toolchain pieces get built:
#
#   - The target-side ("host" in Chromium's words) package set gets the
#     native packages, from cache.nixos.org, for everything the native
#     browser links against, plus glibc and the wrapper's runtime tools, via
#     crossOverlays. Chromium's build-platform half (the "kitchen sink" it
#     also builds for x86_64) stays spliced from the x86_64 set, which
#     crossOverlays don't touch.
#   - The cross clang (x86_64 -> aarch64) is re-pointed at the native glibc,
#     both as the stdenv and as the compiler Chromium calls directly
#     (clang_base_path), so the box ends up with one glibc.
#   - nixpkgs' default.nix/common.nix are used as they are, re-called with a
#     newScope that wraps common.nix's builder to merge extra GN flags and
#     environment, and hands it build-platform versions of the few tools
#     nixpkgs would otherwise build for the target (gnrt, crubit, esbuild,
#     clang-format, bindgen's clang). The result is an ordinary `chromium`
#     package: `.override { enableWideVine = true; }` still works.
#
# What does get built: Chromium, its wrapper, and small wrappers. (Chromium
# builds Rust's std for the target itself; the cross stdenv's clang wrapper
# still references a cross gcc, built once per gcc version.)
#
# Caching: every compile goes through ccache when the builder exposes
# `ccacheDir` to the sandbox (nixos/_mixins/chromium-ccache-builder.nix);
# without it, the wrapper just runs the compiler.
# pkgs is the final package set, which everything here is taken from;
# stockChromium is nixpkgs' own (an overlay's `prev.chromium`), read only for
# what it links against.
{ pkgs, stockChromium, extraGnFlags ? { }, cupsSupport ? true, ccacheDir ? "/var/cache/ccache" }:
let
  inherit (pkgs) lib;
  chromiumDir = pkgs.path + "/pkgs/applications/networking/browsers/chromium";

  # Everything the native browser links against comes from the native set.
  # Derived rather than listed, as in media.nix, so a nixpkgs bump that adds
  # a library can't quietly leave a cross-built one behind.
  nativeBrowser = stockChromium.passthru.browser;
  linked = map (d: d.drvPath) (lib.filter lib.isDerivation
    (nativeBrowser.buildInputs ++ (nativeBrowser.propagatedBuildInputs or [ ])));
  argNames = f: lib.attrNames (lib.functionArgs (import (chromiumDir + "/${f}")));
  isLinked = n:
    let
      r = builtins.tryEval (pkgs ? ${n} && lib.isDerivation pkgs.${n}
        && builtins.elem pkgs.${n}.drvPath linked);
    in
    r.success && r.value;
  linkedNames = lib.filter isLinked (lib.unique (argNames "common.nix" ++ argNames "default.nix"));

  # x86_64 -> aarch64, as in kernel.nix and media.nix.
  cross = import pkgs.path {
    localSystem = "x86_64-linux";
    crossSystem = pkgs.stdenv.hostPlatform.system;
    inherit (pkgs) config; # allowUnfree, for the Widevine build
  };

  # The cross clang, linking against the native glibc -- in two roles, which
  # must not be mixed up:
  #  - the derivation's stdenv: the cross stdenv (builds on x86_64, for
  #    aarch64), as default.nix takes from pkgs.rustc.llvmPackages.stdenv.
  #    A build-platform stdenv here makes mkDerivation treat every input as
  #    both build- and host-side, and NIX_CFLAGS_COMPILE_FOR_BUILD outgrows
  #    the kernel's 128 KiB limit on one environment string.
  #  - the compiler Chromium runs itself (clang_base_path) and bindgen's,
  #    which common.nix takes from buildPackages.rustc.llvmPackages.stdenv.cc.
  nativeLibc = pkgs.stdenv.cc.libc;
  withNativeLibc = cc: cc.override {
    libc = nativeLibc;
    bintools = cc.bintools.override { libc = nativeLibc; };
  };
  hostStdenv = cross.overrideCC cross.rustc.llvmPackages.stdenv
    (withNativeLibc cross.rustc.llvmPackages.stdenv.cc);
  crossLlvm = cross.buildPackages.rustc.llvmPackages;
  hostCc = withNativeLibc crossLlvm.stdenv.cc;

  ccacheEnv = {
    CCACHE_DIR = ccacheDir;
    # The sandbox builds in /build, so paths under it hash the same across
    # versions.
    CCACHE_BASEDIR = "/build";
    CCACHE_NOHASHDIR = "true";
    # The compiler is a Nix wrapper script: hash what it is, not its mtime.
    CCACHE_COMPILERCHECK = "content";
    CCACHE_SLOPPINESS = "include_file_mtime,include_file_ctime,time_macros,pch_defines,random_seed";
    CCACHE_COMPRESS = "true";
    CCACHE_MAXSIZE = "80G";
    # Every build runs as a different auto-allocated uid (see
    # chromium-ccache-builder.nix), so entries must be writable by all.
    CCACHE_UMASK = "000";
  };

  hybrid = import pkgs.path {
    localSystem = "x86_64-linux";
    crossSystem = pkgs.stdenv.hostPlatform.system;
    inherit (pkgs) config;
    crossOverlays = [
      (final: _prev:
        lib.genAttrs linkedNames (n: pkgs.${n}) // {
          inherit (pkgs) glibc;
          libc = pkgs.glibc;
          # What the wrapper script runs, and what the wrapper and installPhase
          # copy or reference without linking.
          inherit (pkgs) bash coreutils gnugrep ed xdg-utils widevine-cdm gtk4
            gsettings-desktop-schemas adwaita-icon-theme vulkan-loader vulkan-headers;

          chromium = final.callPackage (chromiumDir + "/default.nix") {
            inherit cupsSupport;
            # default.nix builds with pkgs.rustc.llvmPackages.stdenv.
            pkgs = final // {
              rustc = final.rustc // {
                llvmPackages = final.rustc.llvmPackages // { stdenv = hostStdenv; };
              };
            };
            # nixpkgs' makeWrapper with the box's own shell in the shebang
            # (its stock choice, via targetPackages, is a cross-built bash).
            makeWrapper = final.buildPackages.makeSetupHook
              {
                name = "make-shell-wrapper-hook";
                propagatedBuildInputs = [ final.buildPackages.dieHook ];
                substitutions.shell = pkgs.runtimeShell;
              }
              (pkgs.path + "/pkgs/build-support/setup-hooks/make-wrapper.sh");
            newScope = scope: fn: args:
              let
                isCommon = toString fn == toString (chromiumDir + "/common.nix");
                bp = final.buildPackages;
                pbb = final.pkgsBuildBuild;
                r = final.newScope scope fn (args // lib.optionalAttrs isCommon {
                  # Only gnrt, crubit and esbuild are built with these, and
                  # only gnrt links openssl: all run during the build.
                  inherit (bp) buildGoModule openssl;
                  # cargo runs during the build too (see rustc below).
                  inherit (pbb) rustPlatform cargo;
                  # Dawn generates sources with a Go program, built and run
                  # on the build machine. Go links through $CC, which in a
                  # cross build is the aarch64 compiler; give it the x86_64
                  # one, and no cgo (as newer Dawn does, crbug.com/516926043).
                  go = pbb.writeShellScriptBin "go" ''
                    export CGO_ENABLED=0
                    export CC=${pbb.stdenv.cc}/bin/cc
                    exec ${pbb.go}/bin/go "$@"
                  '';
                  # Patched in for gconv and locales. glibc is special in the
                  # cross bootstrap and crossOverlays don't reach it through
                  # callPackage, so it goes in by hand.
                  inherit (pkgs) glibc;
                  buildPackages = bp // {
                    # bindgen runs for both halves of the build, each with
                    # that toolchain's compiler flags: target-side calls carry
                    # --target=aarch64-linux-gnu, build-side (x86_64) ones no
                    # target. nixpkgs' bindgen wrapper bakes in one target and
                    # its libc headers, so dispatch on the flags: aarch64 to a
                    # wrapper around the native-libc cross clang, the rest to
                    # the plain x86_64 bindgen.
                    rust-bindgen =
                      let
                        aarch64Bindgen = bp.rust-bindgen.override {
                          rust-bindgen-unwrapped = bp.rust-bindgen-unwrapped.overrideAttrs (o: {
                            passthru = o.passthru // { clang = hostCc; };
                          });
                        };
                      in
                      pbb.writeShellScriptBin "bindgen" ''
                        for a in "$@"; do
                          case "$a" in
                            --target=aarch64*|aarch64-*) exec ${aarch64Bindgen}/bin/bindgen "$@" ;;
                          esac
                        done
                        exec ${pbb.rust-bindgen}/bin/bindgen "$@"
                      '';
                    # Chromium builds Rust's std for the target itself and
                    # passes rustc its own --sysroot; nixpkgs' cross rustc
                    # wrapper adds another ("Option 'sysroot' given more than
                    # once"). The native x86_64 rustc (every LLVM target
                    # built in) is all it needs -- and no cross rustc, or the
                    # cross gcc that one takes, gets built.
                    inherit (pbb) cargo rustfmt;
                    rustc = pbb.rustc // {
                      llvmPackages = pbb.rustc.llvmPackages // {
                        # The compiler Chromium runs (clang_base_path).
                        stdenv = crossLlvm.stdenv // { cc = hostCc; };
                        # Only for a clang-format symlink: any x86_64 one.
                        inherit (pbb.rustc.llvmPackages) clang-tools;
                      };
                    };
                  };
                });
                ccWrapper = bp.writeShellScript "chromium-ccache" ''
                  if [ -d ${ccacheDir} ] && [ -w ${ccacheDir} ]; then
                    exec ${bp.ccache}/bin/ccache "$@"
                  fi
                  exec "$@"
                '';
              in
              if isCommon then
                buildFun: r (base:
                  let e = buildFun base;
                  in e // {
                    gnFlags = (e.gnFlags or { }) // { cc_wrapper = "${ccWrapper}"; } // extraGnFlags;
                    env = (base.env or { }) // (e.env or { }) // ccacheEnv;
                  })
              else r;
          };
        })
    ];
  };
in
hybrid.chromium
