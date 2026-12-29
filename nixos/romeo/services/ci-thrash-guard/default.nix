{pkgs, ...}:
# Pauses CI jobs while the CI memory budget (user-1010.slice, see
# ../forgejo-runner.nix) thrashes, and resumes them when it calms down. On
# 2026-12-29 five homefirst jobs sat at that slice's MemoryHigh for over an
# hour: 2 GB/s of page-cache re-reads, 80% iowait, load ~175, and nix-config's
# own check queued behind them the whole time. Freezing the biggest job (cgroup v2
# freezer, so nothing is killed and it carries on where it stopped) lets the
# others finish. Logic and thresholds: ./guard.py.
let
  ciSlice = "/sys/fs/cgroup/user.slice/user-1010.slice";
  guard = pkgs.writers.writePython3Bin "ci-thrash-guard" {flakeIgnore = ["E501"];} (builtins.readFile ./guard.py);
in {
  environment.systemPackages = [guard];

  systemd.services.ci-thrash-guard = {
    description = "Pause CI jobs while the CI memory budget thrashes";
    wantedBy = ["multi-user.target"];
    after = ["user@1010.service"];
    serviceConfig = {
      ExecStart = "${guard}/bin/ci-thrash-guard --slice ${ciSlice}";
      # Never leave a job frozen behind a stopped or crashed guard.
      ExecStopPost = "${guard}/bin/ci-thrash-guard --slice ${ciSlice} --thaw-all";
      Restart = "always";
      RestartSec = 10;
      # Root only for writing cgroup.freeze in the runner's delegated subtree.
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
      # It must keep up while everything else is starved.
      Nice = -5;
      MemoryMin = "32M";
    };
  };
}
