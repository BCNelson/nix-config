{ config, lib, pkgs, ... }:
let
  dataDirs = config.data.dirs;
in
{
  services.frigate = {
    enable = true;
    # nixpkgs' OpenVINO Python bindings are built against pybind11 3.1.0, which
    # runs keep_alive hooks for rejected overloads, so ov.Tensor(type, shape)
    # throws "Could not activate conditional_keep_alive!" and the detector
    # crashes on its first frame. Build the tensors from numpy arrays instead
    # (the ov.Tensor(array) constructor works). Drop this once
    # https://github.com/NixOS/nixpkgs/pull/576186 lands or a pybind11 release
    # carries https://github.com/pybind/pybind11/pull/6183.
    package = pkgs.frigate.overrideAttrs (finalAttrs: old: {
      # The module runs `python -m frigate` with PYTHONPATH = pythonPath, and
      # nixpkgs builds that from the un-overridden `frigate` argument, so an
      # override is built but never loaded. Point it at this package.
      passthru = old.passthru // {
        pythonPath =
          (old.passthru.python3Packages.makePythonPath finalAttrs.finalPackage.dependencies)
          + ":${finalAttrs.finalPackage}/${old.passthru.python.sitePackages}";
      };
      # Being an override, this is never in the binary cache: romeo rebuilds it
      # on every nixpkgs bump, and the test suite alone takes ~1h there. Some
      # of its tests are wall-clock bounds (event loop not blocked, regexp
      # under 3s, worker queue timeouts) that fail when romeo is busy with the
      # rest of the rebuild, which sank 06d76f3. nixpkgs' Hydra runs them on
      # the unmodified package.
      doInstallCheck = false;
      postPatch = (old.postPatch or "") + ''
        substituteInPlace frigate/detectors/detection_runners.py \
          --replace-fail \
            'self.input_tensor = ov.Tensor(input_element_type, input_shape)' \
            'self.input_tensor = ov.Tensor(np.zeros(tuple(input_shape), dtype=input_element_type.to_dtype()))' \
          --replace-fail \
            'input_tensor = ov.Tensor(input_element_type, input_data.shape)' \
            'input_tensor = ov.Tensor(np.zeros(input_data.shape, dtype=expected_dtype))'
      '';
    });
    checkConfig = false;
    hostname = "frigate.h.b.nel.family";
    settings = {
      database.path = "${dataDirs.level5}/frigate/db/frigate.db";
      ffmpeg = {
        # Use VA-API on the A380 (i915) render device.
        # NOTE: -hwaccel_device alone is a no-op; the -hwaccel method must be
        # set or ffmpeg silently decodes on the CPU. Output format is left
        # unset so decoded frames are auto-downloaded to RAM for the software
        # scale filter Frigate adds to the detect role.
        hwaccel_args = [
          "-hwaccel"
          "vaapi"
          "-hwaccel_device"
          "/dev/dri/by-driver/i915-render"
        ];
      };
      mqtt = {
        enabled = true;
        host = "192.168.3.6";
        port = 1883;
        user = "frigate";
        password = "{FRIGATE_HA_USER_PASSWORD}";
      };
      cameras = {
        doorbell = {
          ffmpeg = {
            inputs = [
              {
                path = "rtsp://127.0.0.1:8554/doorbell";
                roles = [ "record" ];
              }
              {
                path = "rtsp://127.0.0.1:8554/doorbell_sub";
                roles = [ "detect" ];
              }
            ];
          };
          motion.mask = ["0.25,0,0.735,0,0.735,0.07,0.25,0.07"];
          zones = {
            Front_Property = {
              # Got these by using the Frigate zone editor in the UI and then copying from the URL in developer tools
              coordinates = "0,0,1,0,1,0.373,0.904,0.321,0.782,0.279,0.657,0.249,0.604,0.242,0.538,0.237,0.402,0.237,0.308,0.251,0.258,0.258,0.233,0.257,0.22,0.405,0.116,0.38,0.113,0.494,0.117,0.588,0.237,0.614,0.392,0.633,0.591,0.639,0.633,0.637,0.715,0.633,0.793,0.625,0.877,0.618,0.999,0.621,1,1,0,1";
              objects = [ "person" ];
            };
          };
        };
        playroom = {
          ffmpeg = {
            inputs = [
              {
                path = "rtsp://127.0.0.1:8554/playroom";
                roles = [ "record" ];
              }
              {
                path = "rtsp://127.0.0.1:8554/playroom_sub";
                roles = [ "detect" ];
              }
            ];
          };
          motion.mask = ["0.25,0,0.735,0,0.735,0.07,0.25,0.07"];
        };
      };
      # Frigate 0.18 defaults detect.enabled to false; without this the
      # cameras only record, and no objects are ever detected or tracked.
      detect.enabled = true;
      # Match the Reolink sub streams (896x672, 4:3). Frigate's default of
      # 1280x720 made ffmpeg upscale every detect frame ~1.5x in software and
      # squash it to 16:9, which costs CPU and distorts what the model sees.
      # Zones and masks are relative, so they carry over unchanged.
      detect = {
        width = 896;
        height = 672;
      };
      detectors = {
        ov = {
          type = "openvino";
          device = "GPU.0";
        };
      };
      record = {
        enabled = true;
        retain = {
          days = 7;
          mode = "motion";
        };
      };
      snapshots = {
        enabled = true;
        retain = {
          default = 30;
        };
      };
      model = {
        model_type = "yolonas";
        width = 320;
        height = 320;
        input_tensor = "nchw";
        input_pixel_format = "bgr";
        path = "${dataDirs.level5}/frigate/model/yolo_nas_s.onnx";
        labelmap_path = "${dataDirs.level5}/frigate/model/labelmap.txt";
      };
    };
  };

  services.go2rtc = {
    enable = true;
    settings = {
      streams = {
          doorbell = [
            "ffmpeg:http://192.168.3.69/flv?port=1935&app=bcs&stream=channel0_main.bcs&user=service&password=\${CAMERA_PASSWORD}#video=copy#audio=copy#audio=opus"
          ];
          doorbell_sub = [
            "ffmpeg:http://192.168.3.69/flv?port=1935&app=bcs&stream=channel0_ext.bcs&user=service&password=\${CAMERA_PASSWORD}"
          ];
          playroom = [
            "ffmpeg:http://192.168.3.80/flv?port=1935&app=bcs&stream=channel0_main.bcs&user=service&password=\${CAMERA_PASSWORD}#video=copy#audio=copy#audio=opus"
          ];
          playroom_sub = [
            "ffmpeg:http://192.168.3.80/flv?port=1935&app=bcs&stream=channel0_ext.bcs&user=service&password=\${CAMERA_PASSWORD}"
          ];
        };
      rtsp.listen = ":8554";
      webrtc.listen = ":8555";
    };
  };

# TODO: Rename this to camera-password
  age.secrets.frigate-camera-password = {
    rekeyFile = ./secrets/frigate_camera_password.age;
  };

  age.secrets.frigate-ha-user-password = {
    rekeyFile = ./secrets/frigate_ha_user_password.age;
  };

  age.secrets.frigate-plus-api-key = {
    rekeyFile = ./secrets/frigate_plus_api_key.age;
  };

  age-template.files.frigate-env = {
    vars = {
      FRIGATE_CAMERA_PASSWORD = config.age.secrets.frigate-camera-password.path;
      FRIGATE_HA_USER_PASSWORD = config.age.secrets.frigate-ha-user-password.path;
      API_KEY = config.age.secrets.frigate-plus-api-key.path;
    };
    content = ''
      FRIGATE_HA_USER_PASSWORD=$FRIGATE_HA_USER_PASSWORD
      PLUS_API_KEY=$API_KEY
    '';
  };

  age-template.files.go2rtc-env = {
    vars = {
      CAMERA_PASSWORD = config.age.secrets.frigate-camera-password.path;
    };
    content = ''
      CAMERA_PASSWORD=$CAMERA_PASSWORD
    '';
  };

  systemd.services.go2rtc = {
    serviceConfig = {
      EnvironmentFile = config.age-template.files.go2rtc-env.path;
    };
  };

  systemd.services.frigate.serviceConfig = {
    EnvironmentFile = config.age-template.files.frigate-env.path;
    SupplementaryGroups = [ "render" "video" ]; # for access to dev/dri/*
    AmbientCapabilities = "CAP_PERFMON";
    # The module runs under ProtectSystem=strict; the DB lives outside
    # /var/lib/frigate, so it must be writable explicitly.
    ReadWritePaths = [ "${dataDirs.level5}/frigate/db" ];
  };

  # Hide the B580 from OpenVINO so the detector's "GPU.0" is the A380.
  # compute-runtime (NEO) always sorts GPUs by the PCI address in
  # /dev/dri/by-path before applying the mask, so index 1 is the A380
  # (0f:00.0) behind the B580 (06:00.0). That holds across reboots but not
  # if either card moves slot. ZE_ENABLE_PCI_ID_DEVICE_ORDER would be a no-op
  # here: it only stops NEO preferring discrete over integrated GPUs, and
  # romeo has no iGPU. Without the mask, OpenCL lists the B580 first anyway
  # (one platform per product family, newest family first).
  systemd.services.frigate.environment = {
    ZE_AFFINITY_MASK = "1";
    # Name the Intel iHD driver explicitly. Frigate's stats loop calls
    # is_vaapi_amd_driver() every cycle to tell AMD from Intel; with no
    # LIBVA_DRIVER_NAME set it runs bare `vainfo` (no --device), which libva
    # defaults to renderD128 (the B580/Battlemage) where intel-media-driver
    # segfaults on init. Setting this short-circuits that probe (driver !=
    # "radeonsi") so vainfo is never run, and it matches the driver the A380
    # decode already uses.
    LIBVA_DRIVER_NAME = "iHD";
    # nixpkgs' OpenCV/OpenBLAS use OpenMP (libgomp), which sizes its pool to
    # all 32 cores. Each frigate.process:<camera> ran 31 gomp workers that
    # spin in gomp_barrier_wait_end after every tiny per-frame op, burning
    # ~0.7 core per camera on 5 fps sub streams. The upstream image's pip
    # OpenCV doesn't use OpenMP, so it never sees this. Detection runs on
    # the A380, so nothing here needs CPU parallelism.
    OMP_NUM_THREADS = "1";
  };

  services.nginx.virtualHosts."${config.services.frigate.hostname}" = {
    forceSSL = true;
    enableACME = true;
    acmeRoot = null;
  };

  # nginx once lost write access to subdirectories of Frigate's API cache,
  # and every cached request (/api/stats among them, so both checks below)
  # got an empty reply until someone stepped in. What broke the permissions
  # is unknown. The cache only holds responses for seconds, so start clean:
  # nginx recreates it. "+" runs rm as root, so it works whoever owns the
  # files; mkBefore puts it ahead of the module's `nginx -t`, which already
  # creates the cache directory.
  systemd.services.nginx.serviceConfig.ExecStartPre =
    lib.mkBefore [ "+${pkgs.coreutils}/bin/rm -rf /var/cache/nginx/frigate" ];

  # :5000 is the module's internal, unauthenticated nginx listener; :5001
  # (the API itself) and the public vhost both want a login.
  services.bcnelson.checks = {
    frigate-detector = {
      description = "Frigate's object detector is running";
      runtimeInputs = [ pkgs.curl pkgs.jq ];
      script = ''
        detectors=$(curl -fsS -m 10 http://127.0.0.1:5000/api/stats | jq -c '.detectors')
        echo "detectors: $detectors"
        jq -e 'length > 0 and all(.[]; .inference_speed > 0)' <<<"$detectors" >/dev/null
      '';
      alert = {
        severity = "critical";
        for = "10m";
        summary = "Frigate has no working object detector";
        description = "Without a detector Frigate records nothing as an event and sends no notifications. The detector runs on the A380 through OpenVINO (see the overrides in romeo/services/frigate.nix).";
      };
    };

    frigate-cameras = {
      description = "Every Frigate camera is receiving frames";
      runtimeInputs = [ pkgs.curl pkgs.jq ];
      script = ''
        fps=$(curl -fsS -m 10 http://127.0.0.1:5000/api/stats | jq -c '.cameras | map_values(.camera_fps)')
        echo "camera fps: $fps"
        jq -e 'length > 0 and all(.[]; . > 0)' <<<"$fps" >/dev/null
      '';
      alert = {
        for = "10m";
        summary = "A Frigate camera has stopped sending video";
        description = "At least one camera reports 0 fps. Usually the camera is offline or rebooting, or its stream URL changed.";
      };
    };
  };
}
