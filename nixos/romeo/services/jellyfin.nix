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
      # /dev/dri/renderD128). Tested 2026-12-09 with a real HDR10 file
      # through Jellyfin's VAAPI decode -> tonemap_opencl -> VAAPI encode:
      #  - all of /dev/dri: the name renderD128 went to whichever card the
      #    kernel numbered first (the B580 that boot), where OpenCL finds "No
      #    matching devices"; and with both cards visible, Intel's compute
      #    runtime mixes them up and aborts (gmm_helper/resource_info.cpp)
      #    even on the A380.
      #  - A380 only, as renderD128 alone: libva can't open it ("Cannot open
      #    a VA display") when its kernel name is renderD129 -- libdrm looks
      #    the node up by the name in /sys.
      #  - A380 only, under both names: works. The kernel calls it renderD128
      #    or renderD129 depending on probe order, and either now exists.
      "--device=/dev/dri/by-driver/i915-render:/dev/dri/renderD128"
      "--device=/dev/dri/by-driver/i915-render:/dev/dri/renderD129"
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
