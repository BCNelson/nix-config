{ lib, pkgs, genericLinux, ... }:

# Herdr desktop app (https://github.com/herdrdev/herdr-app) -- on trial
# alongside the herdr TUI, not replacing it. The two do not share anything: the
# app is a client of herdr-core (`hc`), a separate runtime with its own
# terminals, machines and ~/.config/herdr-core, so nothing in ./default.nix or
# ./core.nix (agent hooks, the workspace layout, web-ui, mirror, the
# herdr-server units) applies to it. Sessions started in one do not appear in
# the other.
#
# pkgs.herdr-desktop already points the app at pkgs.herdr-core and turns off
# the self-updater, so the app starts that core itself when none is running.
#
# Two settings go on a wrapper rather than in settings.json, which the app
# rewrites itself (a home-manager symlink there would be read-only):
#
# - VK_DRIVER_FILES, on a non-NixOS host only. The app renders through
#   wgpu/Vulkan, and the Vulkan loader otherwise picks up the distro's ICD
#   manifests and fails to dlopen them against Nix's libraries (on redo-3:
#   libLLVM.so.21.1, libz, libdrm not found). Pointing it at Nix's Mesa ICD
#   is all it takes -- the driver has its own RUNPATH and the app already
#   carries the loader in its RUNPATH. This is deliberately not
#   config.lib.nixGL.wrap or nixVulkanIntel as zed.nix uses: those export
#   LD_LIBRARY_PATH, and the app starts herdr-core with its own environment,
#   which core hands to every terminal it opens. Nix library paths in every
#   shell would break the distro's own binaries; this one variable only
#   steers Vulkan programs onto Nix's RADV, which works for them too.
#   Only radeon is listed because redo-3 is the one genericLinux host and it
#   has a Radeon 780M; add the ICD for any other GPU before importing this
#   on another non-NixOS machine.
#
# - HERDR_TELEMETRY=0. Usage telemetry is on by default; per upstream's
#   docs/security.md a source build like this one should not send it anyway,
#   but the variable makes that explicit rather than an accident of how it
#   was built.
#
# - SHELL=fish. Plain terminals get fish from herdr-core's config.toml
#   (./hc.nix), but the app never asks core for an agent: it builds the argv
#   itself from its own $SHELL (window.rs agent_argv), as
#   `$SHELL -ic '"$@"; exec "$0" -i' $SHELL claude ...`. On sierra and redo-3
#   the login shell is bash, so every agent ran under bash and dropped back
#   to bash when it exited. With fish there, it uses its fish form instead
#   (`fish -ic 'command $argv[2..]; exec $argv[1] -i' fish claude`). The
#   app keys that off the basename being exactly `fish`, so this must point
#   at the real binary, not a wrapper with another name. The app also hands
#   its environment to any core it starts, so those terminals see SHELL=fish
#   too, matching the shell they actually run. Whether the agent sees the
#   project's direnv/devenv is a separate fix; see ../../../_mixins/console/full.nix.
#
# Antigravity: the app ships an Antigravity tile (defaults/programs.json,
# run `agy`), and ./default.nix puts antigravity-cli on PATH. agy reports its
# own status to core over OSC 7501 after probing for support, which core
# answers, so there is no hook or AGY_CLI_OSC7501=on to add here.
let
  vulkanDrivers = "${pkgs.mesa}/share/vulkan/icd.d/radeon_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json";

  herdr-desktop = pkgs.symlinkJoin {
    name = "herdr-desktop-wrapped-${pkgs.herdr-desktop.version}";
    paths = [ pkgs.herdr-desktop ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    # The .desktop entry runs a bare `herdr-app`, which depends on the
    # launcher's PATH reaching the profile; point it at the wrapper outright.
    postBuild = ''
      wrapProgram $out/bin/herdr-app \
        --set HERDR_TELEMETRY 0 \
        --set SHELL ${pkgs.fish}/bin/fish ${lib.optionalString genericLinux "--set VK_DRIVER_FILES ${vulkanDrivers}"}

      desktop=share/applications/herdr-app.desktop
      rm $out/$desktop
      substitute ${pkgs.herdr-desktop}/$desktop $out/$desktop \
        --replace-fail "Exec=herdr-app" "Exec=$out/bin/herdr-app"
    '';
    inherit (pkgs.herdr-desktop) meta;
  };
in
{
  # `hc` on PATH too (from ./hc.nix, with its Tailscale transport), so the app
  # finds the same core from a terminal and agents can be pointed at
  # `hc --skill`.
  # ./app.nix provides local.herdrApp, for declaring mods, layouts and keys.
  imports = [ ./hc.nix ./app.nix ];

  home.packages = [ herdr-desktop ];

  local.herdrApp = {
    mods = {
      # New worktree from the repo's default branch (fetched first) rather
      # than from HEAD, which is all the shipped worktree mod offers.
      worktree-main = ./app/mods/worktree-main;

      # The space right-click menu is the shipped `menu`, opened by the
      # shipped `spaces` sidebar, used by the shipped `main` layout -- each
      # names the next, and the app replaces all three on every start. So
      # adding "New worktree from main" to it takes a clone of each:
      # my-menu (the item), my-spaces (opens my-menu), and layouts.my-main
      # below (uses my-spaces). Clones never get upstream updates; re-clone
      # from a newer app with `herdr-app do mod.clone` and reapply the change.
      # The same pair adds pinned spaces (menu Pin/Unpin): the app drops a
      # space with its last tab and has no setting against it, so my-spaces
      # makes a pinned one again in its place (keepPins).
      my-menu = ./app/mods/my-menu;
      my-spaces = ./app/mods/my-spaces;
    };

    layouts.my-main = ./app/layouts/my-main.json;

    keys.global."ctrl-shift-g" = "mod.open:worktree-main";
  };
}
