{ config, pkgs, ... }:
let
  data = "${config.data.dirs.level3}/fastchannels";
  # Silo refuses loopback even with allow_private. Use one origin for the
  # playlist, guide and segments on Romeo's existing livetv bridge.
  ip = "10.89.2.2";
  origin = "http://${ip}:5523";
  tuners = 2;
  unit = "podman-fastchannels.service";
in
{
  # No published ports. The admin UI controls provider sessions. Reach it
  # through SSH to Romeo, forwarding to the bridge IP.
  virtualisation.oci-containers.containers.fastchannels = {
    image = "ghcr.io/kineticman/fastchannels:v6.5.6";
    # The browser and PulseAudio run as fccapture. Give them a path to
    # their own home without granting traversal of the provider database.
    volumes = [
      "${data}:/data"
      "${data}/addons/capture:/fc-capture"
    ];
    environment.FC_CAPTURE_DIR = "/fc-capture";
    environment.PUBLIC_BASE_URL = origin;
    # The i915 render node can trade numbers with xe at boot. FastChannels
    # probes renderD* against sysfs, and libva needs the actual DRM minor.
    # Expose only the A380 and derive its kernel name inside the container.
    entrypoint = "/bin/sh";
    cmd = [
      "-ec"
      ''
        minor=$(printf '%d' "0x$(stat -c %T /dev/dri/i915)")
        ln -s i915 "/dev/dri/renderD$minor"
        exec /app/entrypoint.sh
      ''
    ];
    extraOptions = [
      "--network=livetv"
      "--ip=${ip}"
      "--shm-size=2g"
      "--device=/dev/dri/by-driver/i915-render:/dev/dri/i915"
    ];
  };

  systemd.tmpfiles.rules = [
    "d ${data} 0700 root root - -"
    "d ${data}/addons/capture 0755 root root - -"
  ];
  systemd.services.podman-fastchannels = {
    unitConfig.RequiresMountsFor = [ data ];
    serviceConfig.ExecStartPre =
      "${pkgs.podman}/bin/podman network create --ignore --subnet=10.89.2.0/24 livetv";
  };

  # FastChannels persists these settings separately from its environment.
  # Leave provider credentials and channel selection to its admin UI.
  systemd.services.fastchannels-setup = {
    description = "Configure FastChannels built-in capture for Silo";
    wantedBy = [ unit "multi-user.target" ];
    after = [ unit ];
    bindsTo = [ unit ];
    partOf = [ unit ];
    path = [ pkgs.curl pkgs.jq ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      DynamicUser = true;
      TimeoutStartSec = "4min";
    };
    script = ''
      set -euo pipefail
      api=${origin}/api
      status=$(curl -fsS --retry 30 --retry-delay 2 --retry-all-errors --max-time 8 "$api/capture/status")
      post() {
        curl -fsS --max-time 30 --json "$2" -o /dev/null "$api/$1"
      }
      post settings '{"bridge_enabled":true,"prismcast_enabled":false,"public_base_url":"${origin}"}'
      post settings/lite-mode '{"enabled":false}'
      post capture/config '{"enabled":true,"max_tuners":${toString tuners},"quality":"720p60","stream_format":"hls","encoder":"auto","keep_warm":true}'
      state=$(jq -er '.install.state' <<< "$status")
      case "$state" in
        installed|installing) ;;
        *) post capture/install '{}' ;;
      esac
    '';
  };

  services.silo.provision.liveTV = {
    playlist = "${origin}/feeds/default/m3u/capture/mixed";
    guide = "${origin}/feeds/default/epg.xml";
    streamLimit = tuners;
    sportsGroups = [ "Adults" "Teens" ];
    # Shared profiles belong to the admin account, outside access groups.
    sportsProfiles.bcnelson = [ "Teens" ];
  };
}
