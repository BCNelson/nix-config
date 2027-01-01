{ config, pkgs, ... }:

let
  # Rust image editor with layered PSD support. It renders through wgpu/Vulkan,
  # and nixGL.wrap only sets up GL here (targets.genericLinux.nixGL.vulkan is
  # off), so point the Vulkan loader at Nix's own RADV instead: the distro's ICD
  # manifests name drivers that don't load against Nix's libraries. Same fix,
  # and the full story, in ./_mixins/herdr/desktop.nix.
  photocraft = pkgs.symlinkJoin {
    name = "photocraft-wrapped-${pkgs.photocraft.version}";
    paths = [ pkgs.photocraft ];
    nativeBuildInputs = [ pkgs.makeWrapper ];
    postBuild = ''
      for prog in photocraft photocraft-cli; do
        wrapProgram $out/bin/$prog \
          --set VK_DRIVER_FILES ${pkgs.mesa}/share/vulkan/icd.d/radeon_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json
      done
    '';
    inherit (pkgs.photocraft) meta;
  };
in
{
  imports = [
    ../_mixins/work/redo.nix
    ./_mixins/kwin-adaptive-workspaces.nix
    ./_mixins/power-saver-refresh.nix
    ./_mixins/workstation.nix
    ./_mixins/programs/voxtype.nix
    ./_mixins/programs/goose-desktop.nix
    ./_mixins/herdr/desktop.nix # trial, alongside the herdr TUI
    ./_mixins/herdr/busybar.nix # BUSY Bar on the desk, over USB
    ./_mixins/firefox-home-tailnet.nix # Personal profile -> home tailnet via sidetail
    ./_mixins/sierra-desktops.nix # sierra's monitors as virtual desktops, over sidetail
    ./_mixins/mcp/aws/support.nix
    ./_mixins/mcp/aws/cloudwatch.nix
    ./_mixins/mcp/datadog.nix
    ./_mixins/mcp/gitlab.nix
    ./_mixins/mcp/redo-production-crdb.nix
    ./_mixins/mcp/mongodb-redo-production.nix
    ./_mixins/mcp/mongodb-redo-customer-events.nix
  ];

  home.packages = [
    (config.lib.nixGL.wrap pkgs.winbox4)
    pkgs.gam # Google Workkspace CLI
    (config.lib.nixGL.wrap pkgs.devpod-desktop)
    pkgs.coder
    pkgs.robocode # Robocode Tank Royale
    photocraft
  ];

  # Fedora's podman-docker sets this from /etc/profile.d, which only a login
  # shell reads. herdr-core's terminals start from a fixed environment that
  # doesn't include login-shell additions (see ./_mixins/herdr/hc.nix), so
  # docker clients there would otherwise miss the rootless podman socket.
  home.sessionVariables.DOCKER_HOST = "unix://\${XDG_RUNTIME_DIR}/podman/podman.sock";

  programs.plasma = {
    enable = true;
    kwin.virtualDesktops = {
      names = [ "Left" "Main" "Right" ];
      rows = 1;
    };
  };

  # nixGL exports LIBGL_DRIVERS_PATH / GBM_BACKENDS_PATH / LD_LIBRARY_PATH
  # pointing into /nix/store, which Flatpak forwards into the sandbox where
  # those paths don't resolve. Flatpak Zoom's bundled Qt6 aborts during
  # GL/EGL init because of it; other Flatpaks tolerate it today but shouldn't
  # have to. Strip them via a global per-user Flatpak override.
  home.file.".local/share/flatpak/overrides/global".text = ''
    [Environment]
    unset-environment=LIBGL_DRIVERS_PATH;GBM_BACKENDS_PATH;__EGL_VENDOR_LIBRARY_FILENAMES;LIBVA_DRIVERS_PATH;LD_LIBRARY_PATH
  '';
}
