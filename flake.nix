{
  description = "Bcnleson's NixOS configuration";

  inputs = {
    # Flake utils
    flake-utils-plus.url = "github:gytis-ivaskevicius/flake-utils-plus";
    
    # Nixpkgs
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-unstable.url = "github:nixos/nixpkgs/nixos-unstable";
    nixpkgs-unstable-small.url = "github:nixos/nixpkgs/nixos-unstable-small";
    # TEMPORARY: a nixpkgs rev (nixos-unstable-small, 2026-12-17) where all of
    # these build and are cached, for packages that current nixpkgs breaks and
    # that have no fix in nixpkgs yet. Users: ollama-vulkan on sierra and romeo,
    # whisper-cpp-vulkan for herdr-voice on sierra (both: llama.cpp's Vulkan
    # backend now downloads shaderc inside the build sandbox; nixpkgs PR
    # 606755 is open), and absync on sierra (an old crate no longer compiles
    # with the newer rustc). Move each back to pkgs once it builds there, then
    # delete this input.
    nixpkgs-last-good.url = "github:nixos/nixpkgs/082643466abda56ec087bdb1279e1e1777d9c5ca";
    # Not used by any host: published in the registry as `nixpkgs-stable` for
    # direnv's `use devenv_shared`, so every dev shell builds on one stable
    # release (lib/default.nix). Bump the release here when a new one lands.
    nixpkgs-stable.url = "github:nixos/nixpkgs/nixos-26.11";

    # Home manager - always use unstable
    home-manager-unstable.url = "github:nix-community/home-manager/master";
    home-manager-unstable.inputs.nixpkgs.follows = "nixpkgs-unstable";

    agenix.url = "github:ryantm/agenix";
    agenix-rekey.url = "github:oddlama/agenix-rekey";
    agenix-rekey.inputs.nixpkgs.follows = "nixpkgs-unstable";
    agenix-template.url = "github:jhillyerd/agenix-template/1.0.0";

    authentik-nix = {
      url = "github:nix-community/authentik-nix";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    plasma-manager = {
      url = "github:nix-community/plasma-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.home-manager.follows = "home-manager-unstable";
    };

    nix-formatter-pack.url = "github:Gerschtli/nix-formatter-pack";
    nix-formatter-pack.inputs.nixpkgs.follows = "nixpkgs-unstable";

    disko.url = "github:nix-community/disko";
    disko.inputs.nixpkgs.follows = "nixpkgs-unstable";

    nixos-hardware.url = "github:nixos/nixos-hardware";

    # Add the Nix User Repository (NUR)
    nur.url = "github:nix-community/NUR";

    nixos-generators = {
      url = "github:nix-community/nixos-generators";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    lanzaboote = {
      url = "github:nix-community/lanzaboote/v0.4.2";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    nix-darwin.url = "github:LnL7/nix-darwin/master";
    nix-darwin.inputs.nixpkgs.follows = "nixpkgs-unstable";

    nixarr.url = "github:rasmus-kirk/nixarr";

    zen-browser = {
      url = "github:0xc000022070/zen-browser-flake";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
      inputs.home-manager.follows = "home-manager-unstable";
    };

    scaffold = {
      url = "github:BCNelson/ProjectTemplate";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    cadence = {
      url = "github:BCNelson/cadence";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Home First monorepo: tendant (+ Laya) NixOS modules and packages, run on
    # romeo (nixos/romeo/services/tendant.nix). Deliberately NOT following our
    # nixpkgs: its packages are built against its own pinned nixpkgs and pushed
    # to home-first.cachix.org, so overriding nixpkgs would mean compiling the
    # Flutter web bundle, Go server and Laya's torch stack locally.
    homefirst.url = "git+https://git.bcnelson.dev/home-first/homefirst";

    # The Android herdr-core client's repo. Only its overlay is used, for
    # herdr-agent-parser (modules/home-manager/herdr-agent-parser.nix); the
    # overlay builds with our nixpkgs. Its devenv input (for its dev shell)
    # still shows up in flake.lock, but is never fetched: nothing here reads it.
    herdr-android = {
      url = "git+https://git.bcnelson.dev/bcnelson/herdr-android";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Oscar OS (formerly graphene-nix): re-signed GrapheneOS OTAs, built and
    # served on romeo (nixos/romeo/services/graphene-ota.nix). Must stay a
    # public repo: CI and the hosts fetch inputs without credentials.
    #
    # Deliberately NOT `inputs.nixpkgs.follows`: on its own nixpkgs, oscar-os's
    # packages (the apps baked into the OTA image, oscar-rebuild) are the very
    # derivations its CI already built on romeo, so romeo's auto-update reuses
    # them. Following our nixpkgs changed gradle/jdk/stdenv and made every
    # oscar-os bump rebuild all the apps a second time (7-11 min, ~28G peak
    # on romeo, 2026-12). The price is a second nixpkgs in the lock and in
    # romeo's closure.
    oscar-os.url = "git+https://git.bcnelson.dev/bcnelson/oscar-os";

    # ABSync (AudioBookshelf -> USB players / Yoto) desktop app, installed on
    # sierra (home-manager/bcnelson/sierra.nix). Only its nix/package.nix is
    # used, built against the host's pkgs; its devenv/rust-overlay inputs (dev
    # shell only) are locked but never fetched. Must stay public.
    absync = {
      url = "git+https://git.bcnelson.dev/bcnelson/ABSync";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Board games web server + wasm client, at games.nel.family on romeo
    # (nixos/romeo/services/boardgames.nix). Must stay public. Not following
    # our nixpkgs: its Rust toolchain comes from rust-toolchain.toml via
    # devenv's rust-overlay, and its own nixpkgs is the one its builds were
    # checked against.
    boardgames.url = "git+https://git.bcnelson.dev/bcnelson/boardgames";

    # Into the Fray server, wasm web client and mini-game plugins, at
    # fray.nel.family on romeo (nixos/romeo/services/fray.nix). Must stay
    # public (whiskey's forgejo provisioner keeps it so). Not following our
    # nixpkgs, for the same reason as boardgames: its toolchain comes from
    # rust-overlay against its own pinned nixpkgs.
    intoTheFray.url = "git+https://git.bcnelson.dev/bcnelson/intoTheFray";

    system-manager = {
      url = "github:numtide/system-manager";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };

    # Pi extensions are sourced and dependency-built by Nix rather than allowing
    # `pi install` to fetch mutable package contents at runtime.
    pi-mcp-adapter = {
      url = "github:nicobailon/pi-mcp-adapter/2606ec21d70ab0f6d862ecef5bc734c47d44034b";
      flake = false;
    };

    pi-permission-system = {
      url = "github:gotgenes/pi-packages/da9db2864cd40cc7902c2eae2ffccb8f7ac6a2bb";
      flake = false;
    };

    nixgl = {
      url = "github:nix-community/nixGL";
      inputs.nixpkgs.follows = "nixpkgs-unstable";
    };
  };

  outputs = inputs@{ self, flake-utils-plus, ... }:
    let
      libx = import ./lib { inherit inputs; stateVersion = "23.05"; outputs = self; };
    in
    flake-utils-plus.lib.mkFlake {
      inherit self inputs;

      supportedSystems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" "x86_64-darwin" ];

      channels.nixpkgs.input = inputs.nixpkgs;
      # Every host defaults to this channel (lib/default.nix mkHost). The
      # patches are build fixes merged to master 2026-12-26 but
      # not yet in nixos-unstable; drop each once the channel has it:
      #   607160 python3Packages.hid-parser (solaar on sierra)
      #   607168 platformio: remove marshmallow override (sierra's udev rules)
      #   607502 prusa-slicer: fix build with newer clang (sierra)
      channels.nixpkgs-unstable = {
        input = inputs.nixpkgs-unstable;
        patches = [
          ./patches/607160.patch
          ./patches/607168.patch
          ./patches/607502.patch
        ];
      };
      channels.nixpkgs-unstable-small.input = inputs.nixpkgs-unstable-small;
      channels.nixpkgs-unstable-small-patched = {
        input = inputs.nixpkgs-unstable-small;
        patches = [ ./patches/405787.patch ];
      };

      channelsConfig.allowUnfree = true;

      nixosConfigurations = {
        "tango-1" = libx.mkHost { hostname = "tango-1"; usernames = [ "bcnelson" ]; desktop = "bigscreen"; system = "aarch64-linux"; };
        # INSERT_NEW_HOST_CONFIG_HERE
        "wyse-1" = libx.mkHost { hostname = "wyse-1"; usernames = [ "bcnelson" ]; };
        "qilin-1" = libx.mkHost { hostname = "qilin-1"; usernames = [ "bcnelson" "ldporter" ]; desktop = "kde6"; };
        "xray-3" = libx.mkHost { hostname = "xray-3"; usernames = [ "bcnelson" "hlnelson" ]; desktop = "kde6"; };
        "charlie-1" = libx.mkHost { hostname = "charlie-1"; usernames = [ "bcnelson" ]; };
        "golf-4" = libx.mkHost { hostname = "golf-4"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "golf-3" = libx.mkHost { hostname = "golf-3"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "bravo-1" = libx.mkHost { hostname = "bravo-1"; usernames = [ "bcnelson" "brnelson" "hlnelson" ]; desktop = "kde6"; };
        "ryuu-2" = libx.mkHost { hostname = "ryuu-2"; usernames = [ "bcnelson" ]; };
        "berg-1" = libx.mkHost { hostname = "berg-1"; usernames = [ "bcnelson" "dsross" ]; desktop = "kde6"; };
        "sierra-2" = libx.mkHost { hostname = "sierra-2"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "xray-2" = libx.mkHost { hostname = "xray-2"; usernames = [ "bcnelson" "hlnelson" ]; desktop = "kde6"; };
        "golf-2" = libx.mkHost { hostname = "golf-2"; usernames = [ "bcnelson" ]; desktop = "kde6"; };
        "iso_console" = libx.mkHost {
          hostname = "iso_console";
          usernames = [ "nixos" ];
          # Take the installer module from the same nixpkgs as the channel:
          # mixing them breaks whenever unstable-small drops an option
          # unstable still sets (e.g. boot.initrd.systemd.enable).
          nixosMods = inputs.nixpkgs-unstable-small + "/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix";
          channelName = "nixpkgs-unstable-small-patched";
        };
        "iso_desktop" = libx.mkHost { 
          hostname = "iso_desktop";
          usernames = [ "nixos" ];
          nixosMods = inputs.nixpkgs-unstable + "/nixos/modules/installer/cd-dvd/installation-cd-graphical-calamares.nix";
          desktop = "kde6";
        };
        "romeo-2" = libx.mkHost { hostname = "romeo-2"; usernames = [ "bcnelson" ]; };
        "whiskey-1" = libx.mkHost { hostname = "whiskey-1"; usernames = [ "bcnelson" ]; nixosMods = inputs.disko.nixosModules.disko; };
        "vor-2" = libx.mkHost { hostname = "vor-2"; usernames = [ "bcnelson" ]; };
      };

      outputsBuilder = channels: let
        pkgs = channels.nixpkgs-unstable;
      in {
        formatter = inputs.nix-formatter-pack.lib.mkFormatter {
          inherit pkgs;
          config.tools = {
            alejandra.enable = false;
            deadnix.enable = true;
            statix.enable = true;
          };
        };

        packages = import ./pkgs pkgs;

        devShells = let
          pkgsWithOverlays = import inputs.nixpkgs-unstable {
            inherit (pkgs.stdenv.hostPlatform) system;
            config.allowUnfree = true;
            overlays = [
              inputs.agenix-rekey.overlays.default
              inputs.rust-overlay.overlays.default
              self.overlays.modifications
            ];
          };
        in import ./shell.nix {
          inherit inputs;
          outputs = self;
          pkgs = pkgsWithOverlays;
          inherit (pkgs.stdenv.hostPlatform) system;
          inherit (inputs.nixpkgs-unstable) lib;
        };
      };

      overlays = import ./overlays { inherit inputs; };
      nixosModules = import ./modules/nixos;
      homeModules = import ./modules/home-manager;

      # Standalone home-manager for non-NixOS hosts
      homeConfigurations = {
        "bcnelson@redo-3" = libx.mkStandaloneHome {
          hostname = "redo-3";
          username = "bcnelson";
          desktop = "kde6";
        };
      };

      # system-manager for non-NixOS hosts
      systemConfigs = {
        "redo-3" = libx.mkSystemManager {
          hostname = "redo-3";
          usernames = [ "bcnelson" ];
          desktop = "kde6";
        };
      };

      # oscar-os phones (Declarative Android): `oscar-rebuild switch --flake .#<name>`
      # builds androidConfigurations.<name>.config.build.bundle and applies it
      # over USB. See phones/caiman.nix.
      androidConfigurations = {
        caiman = inputs.oscar-os.lib.androidSystem { modules = [ ./phones/caiman.nix ]; };
      };

      # system-manager hosts carry age.secrets too (see
      # ./system-manager/_mixins/agenix.nix), and agenix-rekey only ever reads
      # `config.age.rekey` and `config.age.secrets` off a node -- nothing
      # NixOS-specific -- so passing their configs alongside the NixOS ones makes
      # `just rekey` cover every host uniformly. `makeSystemConfig` returns the
      # toplevel derivation with config in passthru; project just that attribute
      # rather than handing agenix-rekey a derivation to walk.
      # lib/agenix-rekey.nix is upstream's `configure` with a patch that rekeys
      # new and edited secrets without a key touch; see there.
      agenix-rekey = import ./lib/agenix-rekey.nix {
        inherit inputs;
        nixosConfigurations =
          self.nixosConfigurations
          // builtins.mapAttrs (_: cfg: { inherit (cfg) config; }) self.systemConfigs;
        userFlake = self;
      };
    };
}
