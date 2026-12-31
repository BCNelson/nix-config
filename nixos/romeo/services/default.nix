{pkgs, ...}: let
  cadencePingExec = slug:
    pkgs.writeShellScript "cadence-ping-${slug}" ''
      exec ${pkgs.curl}/bin/curl -fsS -m 10 --retry 2 --retry-delay 2 \
        "https://health.b.nel.family/ping/$(cat /run/agenix/cadence_check_${builtins.replaceStrings ["-"] ["_"] slug})"
    '';
in {
  imports = [
    ./actual.nix
    ./audiobookshelf.nix
    ./calibre-web-automated.nix
    # Off for now (2026-12-20): Silo has taken over media.nel.family. Live TV
    # only fed Jellyfin, so it goes too. Their data is untouched -- Jellyfin's
    # config in level5/jellyfin and cache in level7/jellyfin, live TV's sign-ins
    # in level3/{fastchannels,prismcast} -- so importing these again (and
    # pointing media.nel.family back at port 8096 in ../default.nix) brings
    # them back as they were, once media.nel.family's Jellyfin vhost (removed
    # from ../default.nix in the same commit) is restored and Silo moved off it.
    # ./livetv.nix
    # ./jellyfin.nix
    ./fastenhealth.nix
    ./foundryvtt.nix
    ./kobodl.nix
    ./libation.nix
    ./mealie.nix
    ./paperless-oidc.nix
    ./nixBinaryCacheProxy.nix
    ./thinClientBuilder.nix
    ./romm.nix
    ./syncthing.nix
    ./frigate.nix
    ./gotosocial.nix
    ./matrix.nix
    ./ollama.nix
    ./searxng.nix
    ./librechat.nix
    ./cli-proxy-api.nix
    ./age-template-restarts.nix
    ./family-cluster
    ./bifrost.nix
    ./goose.nix
    ./openclaw.nix
    ./immich.nix
    ./immichframe.nix
    ./forgejo-runner.nix
    ./ci-thrash-guard
    ./openbao.nix
    ./opengym.nix
    ./foreman.nix
    ./almanac.nix
    ./peertube.nix
    ./factorio.nix
    ./tendant.nix
    ./openprm.nix
    ./linkwarden.nix
    ./graphene-ota.nix
    ./silo.nix
    ./ytdl-sub.nix
    ./ytdl-sub-nebula.nix
    ./ytdl-sub-dropout.nix
    ./boardgames.nix
    ./fray.nix
  ];

  systemd.timers.podman-auto-update = {
    enable = true;
    wantedBy = ["multi-user.target"];
  };

  systemd.services.podman-auto-update.serviceConfig.ExecStartPost = [
    "+${cadencePingExec "podman-auto-update-romeo"}"
  ];

  age.secrets.cadence_check_podman_auto_update_romeo.rekeyFile =
    ../../../secrets/store/cadence/checks/podman-auto-update-romeo.age;
}
