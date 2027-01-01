{
  lib,
  buildNpmPackage,
  fetchFromGitHub,
  fetchurl,
  makeWrapper,
  nodejs_22,
  runCommand,
  unzip,
}:
# openNutrition: self-hosted food, supplement and body-weight diary, by the
# author of openGym (../opengym). Upstream ships a docker compose stack; this is
# the same Next.js standalone server built natively, plus what its "tools" image
# does, bundled down to two scripts:
#
#   opennutrition              the web app and API
#   opennutrition-import-foods loads the bundled foods, then any USDA files given
#
# Consumed by modules/nixos/opennutrition.nix.
let
  # Moved by update.sh, daily: .forgejo/workflows/opennutrition.yml.
  pins = lib.importJSON ./pins.json;

  usda = name: hash:
    fetchurl {
      url = "https://fdc.nal.usda.gov/fdc-datasets/${name}.zip";
      inherit hash;
    };
in
{
  opennutrition = buildNpmPackage (finalAttrs: {
    pname = "opennutrition";
    inherit (pins) version npmDepsHash;

    src = fetchFromGitHub {
      owner = "DuarteSantos8";
      repo = "openNutrition";
      tag = "v${pins.version}";
      inherit (pins) hash;
    };

    # Adds OpenID Connect sign-in beside passkeys and passwords, and a switch
    # that closes every local way to an account. Upstream has no SSO yet
    # (docs/integration-opengym.md lists it as "later"). Off unless configured,
    # and written to be upstreamable as it is, tests included.
    #
    # It adds no Drizzle migration on purpose: Drizzle skips migrations older
    # than the last one applied, so one of ours could silently swallow one of
    # upstream's after a bump. The one table it needs is made on first use.
    #
    # After a version bump: clone, `git checkout v<new>`, `git apply` this, fix
    # rejects, `git add -N . && git diff > oidc.patch`.
    patches = [ ./oidc.patch ];

    nodejs = nodejs_22;
    # No install script is needed: sharp and esbuild ship prebuilt binaries as
    # optional dependencies, and sharp's script would try to reach the network.
    npmFlags = [ "--ignore-scripts" ];

    nativeBuildInputs = [ makeWrapper ];
    env.NEXT_TELEMETRY_DISABLED = "1";

    # The importers are TypeScript run through tsx from a full node_modules
    # upstream. Bundled, they run beside the server on the modules it already has.
    postBuild = ''
      node_modules/.bin/esbuild scripts/seed.ts scripts/import/usda.ts \
        --bundle --platform=node --format=esm --out-extension:.js=.mjs \
        --external:postgres --external:@electric-sql/pglite --external:sharp \
        --external:web-push \
        --outbase=scripts --outdir=importers
    '';

    installPhase = ''
      runHook preInstall

      app=$out/share/opennutrition
      mkdir -p $app $out/bin
      cp -r .next/standalone/. $app/
      cp -r .next/static $app/.next/static
      cp -r public drizzle seed importers $app/

      makeWrapper ${lib.getExe nodejs_22} $out/bin/opennutrition \
        --set NODE_ENV production \
        --set NEXT_TELEMETRY_DISABLED 1 \
        --set NEXT_MANUAL_SIG_HANDLE true \
        --chdir $app --add-flags $app/server.js

      # Safe to repeat: every importer upserts by (source, source id).
      cat > $out/bin/opennutrition-import-foods <<EOS
      #!/bin/sh
      set -eu
      cd $app
      ${lib.getExe nodejs_22} importers/seed.mjs
      for f in "\$@"; do ${lib.getExe nodejs_22} importers/import/usda.mjs "\$f"; done
      EOS
      chmod +x $out/bin/opennutrition-import-foods

      runHook postInstall
    '';

    # Upstream's tests plus the ones oidc.patch adds, on an in-process database.
    # Apart from the package so that a deploy never waits for them; the daily
    # update does (.forgejo/scripts/check-opennutrition.sh).
    passthru.unitTests = finalAttrs.finalPackage.overrideAttrs {
      pname = "opennutrition-unit-tests";
      buildPhase = ''
        runHook preBuild
        # One test writes and runs a script; the sandbox has no /usr/bin/env.
        grep -rl '#!/usr/bin/env node' tests | xargs -r sed -i 's|#!/usr/bin/env node|#!${lib.getExe nodejs_22}|'
        npm run typecheck
        npm test
        runHook postBuild
      '';
      postBuild = "";
      installPhase = "touch $out";
      dontFixup = true;
    };

    meta = {
      description = "Self-hosted food, supplement and body-weight diary";
      homepage = "https://github.com/DuarteSantos8/openNutrition";
      license = lib.licenses.agpl3Plus;
      platforms = lib.platforms.linux;
      mainProgram = "opennutrition";
    };
  });

  # The seed upstream bundles is 363 foods, too few to log real meals with. These
  # two are what its docs recommend on top: about 13,000 generic foods and
  # as-eaten dishes with full nutrients. CC0. SR Legacy is final; the survey file
  # gets a new release every two years.
  opennutrition-foods =
    runCommand "opennutrition-foods"
      {
        nativeBuildInputs = [ unzip ];
        srLegacy = usda "FoodData_Central_sr_legacy_food_json_2018-04" "sha256-D+iuSGosjrQsuWQT8FjetRhjpGyPuO60sftFAG3TOO8=";
        survey = usda "FoodData_Central_survey_food_json_2024-10-31" "sha256-37Bq593Dl8zVcLkcFLdUOKsro59k8i0yH2HUpSp38+s=";
        meta.license = lib.licenses.cc0;
      }
      ''
        mkdir $out
        # The importer reads .json.gz, and takes the version from the file name.
        unzip -p $srLegacy | gzip -9n > $out/sr_legacy_2018-04.json.gz
        unzip -p $survey | gzip -9n > $out/survey_2024-10-31.json.gz
      '';
}
