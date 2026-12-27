# This file defines overlays
{ inputs, ... }:
{
  # This one brings our custom packages from the 'pkgs' directory
  # plus herdr-agent-parser, packaged in the herdr-android repo.
  additions = final: prev: import ../pkgs final.pkgs // inputs.herdr-android.overlays.default final prev;

  # Fixes, patches and wrappers on nixpkgs packages.
  #
  # Newer versions than nixpkgs has do NOT go here: add ./bumps/<attr>.nix
  # instead (see ./bumps/default.nix). Those are composed in front, so `prev`
  # below already holds whichever version won.
  modifications = inputs.nixpkgs-unstable.lib.composeExtensions (import ./bumps { inherit inputs; }) (final: prev: {
    # libsForQt5.sddm = nixpkgs-unstable.libsForQt5.sddm;

    # moviepy 2.2.1's ffmpeg_reader tests fail against nixpkgs' current ffmpeg
    # (OSError from the reader; 2026-12-26 nixpkgs-unstable). It only reaches
    # us through kokoro -> ... -> wandb in herdr-voice-kokoro on sierra, which
    # never touches video, so skip the suite. Drop once nixpkgs' builds again.
    # devenv's nix (nixComponents_git) now builds against libgit2 2.0, whose
    # renamed status API (GIT_STATUS_OPT_*, git_status_foreach_ext) nix 2.35's
    # fetchers don't compile against. Build it on the regular libgit2, as in
    # https://github.com/NixOS/nixpkgs/issues/606560; drop once that's fixed.
    # workaround: devenv-libgit2
    devenv = prev.devenv.override {
      nixVersions = prev.nixVersions // {
        nixComponents_git = prev.nixVersions.nixComponents_git.overrideScope (
          _: _: { inherit (prev) libgit2; }
        );
      };
    };

    pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
      (_: pyprev: {
        moviepy = pyprev.moviepy.overridePythonAttrs { doCheck = false; }; # workaround: moviepy-tests

        # nixpkgs PR 607160 (merged 2026-12-26, not yet in nixos-unstable):
        # hid-parser pins flit_core < 4 but builds fine with 4.2. Needed for
        # solaar on sierra. --replace-quiet so it turns into a no-op rather
        # than a build failure once the channel has the fix; foreman's
        # workaround-cleanup then removes it (lib/workarounds.nix).
        # workaround: hid-parser-flit
        hid-parser = pyprev.hid-parser.overridePythonAttrs (old: {
          postPatch = (old.postPatch or "") + ''
            substituteInPlace pyproject.toml \
              --replace-quiet "'flit_core >=3.2,<4'" "'flit_core'"
          '';
        });
      })
    ];

    # gdal 3.13.1's zarr sharding test expects a `zarr.json.gmac` sidecar that
    # isn't produced in the `useMinimalFeatures = true` build (pulled in by
    # vtk -> freecad), so it fails with `assert None is not None` in
    # gdrivers/zarr_driver.py. Deselect just that test to unblock the build.
    # overrideAttrs survives vtk's `.override { useMinimalFeatures = true; }`.
    gdal = prev.gdal.overrideAttrs (old: {
      disabledTestPaths = (old.disabledTestPaths or [ ]) ++ [
        "gdrivers/zarr_driver.py::test_zarr_read_simple_sharding"
      ];
    });

    # Same hook, LIBSQLITE3_SYS_USE_PKG_CONFIG=1: voxtype 1.1.1 has no sqlite
    # in its buildInputs, so its binaries fail to link (`cannot find
    # -lsqlite3`). voxtype-vulkan (used on redo-3) inherits this override.
    # Drop once nixpkgs' voxtype lists sqlite itself.
    voxtype = prev.voxtype.overrideAttrs (old: {
      buildInputs = (old.buildInputs or [ ]) ++ [ final.sqlite ];
    });

    # GAM 7.43.04 pins chardet==5.2.0 in its pyproject, but nixpkgs now ships
    # chardet 6.0.0, so pythonRuntimeDepsCheckHook fails with
    # `chardet==5.2.0 not satisfied by version 6.0.0.post1`. Relax the pin;
    # chardet 6.x is API-compatible for GAM's CSV encoding detection.
    # Setting pythonRelaxDeps via overrideAttrs works because gam uses the
    # finalAttrs fixpoint, so mk-python-derivation auto-adds pythonRelaxDepsHook.
    #
    # nixpkgs' pythonMetadataCheck (2026-12) also requires pname to be the
    # Python project name, which for gam is "gam7" (pyproject.toml); nixpkgs
    # still says "gam", so the build fails "No package metadata was found for
    # gam". meta.mainProgram stays "gam".
    gam = prev.gam.overrideAttrs (old: {
      pname = "gam7"; # workaround: gam-pname
      pythonRelaxDeps = (old.pythonRelaxDeps or [ ]) ++ [ "chardet" ];
    });

    # mongodb-compass builds via a custom `buildCommand`, which skips the
    # standard fixupPhase and so calls `wrapGAppsHook` manually. nixpkgs
    # redesigned wrapGAppsHook to be output-aware (it indexes
    # `wrapGAppsHookHasRunForOutput["$output"]` and auto-discovers binaries in
    # `$prefix/bin`), but inside buildCommand neither `$output` nor `$prefix`
    # is set, so the empty associative-array subscript aborts with
    # `wrapGAppsHookHasRunForOutput: bad array subscript`. The new hook also no
    # longer takes a program-path argument. Set output/prefix and drop the arg.
    mongodb-compass = prev.mongodb-compass.overrideAttrs (old: {
      buildCommand = builtins.replaceStrings
        [ "wrapGAppsHook $out/bin/mongodb-compass" ]
        [ "output=out prefix=\"$out\" wrapGAppsHook" ]
        old.buildCommand;
    });

    # Wrap claude-code with extra tools it needs on PATH (any version, bumped
    # or not).
    claude-code = prev.claude-code.overrideAttrs (oldAttrs: {
      postFixup = (oldAttrs.postFixup or "") + ''
        wrapProgram $out/bin/claude \
          --prefix PATH : ${final.lib.makeBinPath [
            final.coreutils-full
            final.findutils
            final.gnumake
            final.gnused
            final.gnugrep
            final.bash
            final.sox
          ]}
      '';
    });

    # 7.3.4-zen1 panics at boot: its sched-alt merge left a second, unguarded
    # `worker->current_at = worker->task->...` line after the
    # `if (worker->task)` in process_one_work(). BH workqueue workers have no
    # task, so the first BH work item (on sierra, xhci_pci registering the USB 3
    # root hub) dereferences NULL+0x138 in ksoftirqd. Fixed in 7.3.4-zen2
    # (zen-kernel#425, nixpkgs#586820), which reached nixos-unstable-small and
    # its binary cache days before nixos-unstable did.
    #
    # Swap in -small's package set whole rather than overrideAttrs'ing zen1 to
    # the zen2 source: any override changes the store path, and then nothing
    # has it cached and every zen host compiles the kernel. The version string
    # is "7.3.4" for both, so match on modDirVersion. Once the channel moves
    # past zen1 this hands back to it by itself; delete it then.
    linuxPackages_zen =
      if prev.linuxPackages_zen.kernel.modDirVersion == "7.3.4-zen1" then
        inputs.nixpkgs-unstable-small.legacyPackages.${final.stdenv.hostPlatform.system}.linuxPackages_zen
      else
        prev.linuxPackages_zen;
  });

  # When applied, the unstable nixpkgs set (declared in the flake inputs) will
  # be accessible through 'pkgs.unstable'
  unstable-packages = final: _prev: {
    unstable = import inputs.nixpkgs-unstable {
      inherit (final.stdenv.hostPlatform) system;
      config = {
        allowUnfree = true;
        permittedInsecurePackages = [
          "electron-25.9.0"
          "libsoup-2.74.3"
        ];
      };
    };
  };
}
