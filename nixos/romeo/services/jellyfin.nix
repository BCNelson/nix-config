{ config, ... }:
let
  dataDirs = config.data.dirs;
in
{
  virtualisation.oci-containers.containers.jellyfin = {
    image = "docker.io/jellyfin/jellyfin";
    user = "1000:1000";
    ports = [ "127.0.0.1:8096:8096" ];
    volumes = [
      "${dataDirs.level5}/jellyfin/config:/config"
      "${dataDirs.level7}/jellyfin/cache:/cache"
      "${dataDirs.level6}/media:/media:ro"
    ];
    environment = {
      JELLYFIN_PublishedServerUrl = "https://media.nel.family";
    };
    extraOptions = [
      # Only the A380, under the name Jellyfin's config uses (VaapiDevice =
      # /dev/dri/renderD128). Passing all of /dev/dri left that name to
      # whichever card the kernel numbered first -- on 2026-12-09 that was
      # the B580, which Intel's OpenCL runtime doesn't expose alongside the
      # A380 (only one card shows up), so VAAPI->OpenCL tone mapping found
      # "No matching devices". Same pattern as prismcast in livetv.nix.
      "--device=/dev/dri/by-driver/i915-render:/dev/dri/renderD128"
      "--device=/dev/dri/by-driver/i915-card:/dev/dri/card0"
      "--group-add=303"
      "--health-startup-cmd=for i in $(seq 1 10); do curl -fsS http://127.0.0.1:8096/health >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1"
      "--health-startup-success=1"
    ];
    labels = {
      "io.containers.autoupdate" = "registry";
    };
  };
}
