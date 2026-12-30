{ config, lib, pkgs, ... }:

let
  trek = config.site.apps.trek;
  trek-pkg = pkgs.callPackage ./package.nix { };
  # Links to the package, as the server writes beside its own files
  trek-runtime = "${trek.dir}/runtime";
  trek-plugins-dir = "${trek-runtime}/server/data/plugins";
  trek-secrets-env = "/run/trek/secrets.env";
  # Where TREK itself keeps it, as server/data is linked to ${trek.dir}/data
  trek-encryption-key = "${trek.dir}/data/.encryption_key";
  # Removing a plugin from here uninstalls it on the next start
  trek-plugins = [
    {
      id = "flight-tracker";
      src = pkgs.fetchzip {
        name = "trek-plugin-flight-tracker";
        url = "https://github.com/fbnlrz/trek-track/archive/v2.0.0.tar.gz";
        hash = "sha256-r++zNN+tzjKLSLIvSSlc8jKRPCA6jRIEYfhe25r9MO0=";
        postFetch = ''
          find $out -name '*.html' -exec ${lib.getExe trek-pkg.injectUi} {} +
        '';
      };
      settings.aerodatabox_key = trek.secrets.aerodatabox-key.credential;
    }
  ];
  # Plugins can't be set up through environment variables, and the admin API needs a
  # session, which an OIDC-only instance can't give a script. So this calls TREK's own
  # services, without starting any plugin: the server does that for each enabled one.
  trek-reconcile = pkgs.writeText "trek-reconcile.js" ''
    process.env.NODE_ENV = 'production';

    const fs = require('node:fs');
    const path = require('node:path');
    // Written by the same preStart, so the unit's EnvironmentFile predates it
    process.loadEnvFile(process.argv[2]);
    // This file is in the store; the code it drives is in the runtime tree.
    const serverRequire = require('node:module').createRequire(
      path.join(process.cwd(), 'noop.js'));
    serverRequire('reflect-metadata');
    serverRequire('tsconfig-paths/register');

    const { NestFactory } = serverRequire('@nestjs/core');
    const { MikroORM } = serverRequire('@mikro-orm/core');
    const { AppModule } = serverRequire('./dist/nest/app.module');
    const { DatabaseLifecycle } = serverRequire('./dist/nest/database/database-lifecycle.service');
    const { withRequestContext } = serverRequire('./dist/nest/database/request-context');
    const { PluginsRepository } = serverRequire('./dist/db/repositories/Plugins.repository');
    const { PluginsService } = serverRequire('./dist/nest/plugins/plugins.service');
    const { PluginRuntimeService } = serverRequire('./dist/nest/plugins/plugin-runtime.service');
    const { hostSatisfies, hostVersion } = serverRequire('./dist/nest/plugins/install/host-compat');
    const { isKnownPermission } = serverRequire('./dist/nest/plugins/protocol/envelope');

    const declared = ${builtins.toJSON
      (map (p: { inherit (p) id settings; }) trek-plugins)};

    async function reconcilePlugins(app) {
      const runtime = app.get(PluginRuntimeService, { strict: false });
      const pluginsService = app.get(PluginsService, { strict: false });
      const plugins = app.get(PluginsRepository, { strict: false });
      const { skipped } = await runtime.rescan();
      for (const id of skipped) console.warn(`trek: plugin ''${id} failed discovery`);

      const wanted = new Set(declared.map((p) => p.id));
      for (const { id } of await plugins.listDepRows()) {
        if (wanted.has(id)) continue;
        console.log(`trek: uninstalling undeclared plugin ''${id}`);
        await runtime.uninstall(id, false);
      }

      for (const { id, settings } of declared) {
        const row = await plugins.findActivationGate(id);
        if (!row) {
          console.warn(`trek: declared plugin ''${id} was not discovered`);
          continue;
        }
        for (const [key, file] of Object.entries(settings)) {
          try {
            const value = fs.readFileSync(file, 'utf8').trim();
            if (value) await pluginsService.updateInstanceConfig(id, { [key]: value });
          } catch (err) {
            console.warn(`trek: ''${id}.''${key} not set: ''${err.message}`);
          }
        }
        // Declaring a plugin is the operator's consent to run it, outside its
        // author's TREK range included; renewed each start, as TREK asks again
        // after a plugin update or a new major.
        if (row.version && !hostSatisfies(row.trek_range)) {
          console.warn(`trek: running ''${id} outside its TREK range ''${row.trek_range}`);
          await plugins.acceptTrekRange(id, row.version, hostVersion());
        }
        const permissions = JSON.parse(row.permissions || '[]').filter(isKnownPermission);
        await plugins.grantPermissionsAndEnable(id, JSON.stringify(permissions));
      }
    }

    // Not worth failing the unit for: that keeps the site down over stale plugins.
    async function main() {
      const app = await NestFactory.create(AppModule, { logger: ['error', 'warn'] });
      try {
        await app.get(DatabaseLifecycle).open();
        await withRequestContext(app.get(MikroORM), () => reconcilePlugins(app));
      } finally {
        await app.close();
      }
    }

    main()
      .catch((err) => console.error(`trek: plugin reconcile failed: ''${err.stack || err.message}`))
      .finally(() => process.exit(0));
  '';
in {
  site.apps.trek.enabled = true;

  systemd.services.trek = {
    description = "TREK collaborative travel planner";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    environment = {
      NODE_ENV = "production";
      PORT = toString trek.port;
      APP_URL = trek.url;
      TZ = config.time.timeZone;
      TRUST_PROXY = "1";
      FORCE_HTTPS = "false";
      COOKIE_SECURE = "true";
      TREK_PLUGINS_DIR = trek-plugins-dir;
      # Needed for MAPBOX_ACCESS_TOKEN to take effect. It also locks these settings, backups,
      # plugin sideloading and the Immich and AirTrail integrations in the admin UI.
      TREK_MANAGED = "true";
      OIDC_ISSUER = config.site.apps.authelia.url;
      OIDC_CLIENT_ID = "trek";
      OIDC_DISPLAY_NAME = "Authelia";
      OIDC_ONLY = "true";
      OIDC_SCOPE = "openid email profile groups";
      OIDC_ADMIN_CLAIM = "groups";
      OIDC_ADMIN_VALUE = trek.groups.admin;
    };
    preStart = ''
      find ${trek-runtime}/server -mindepth 1 -maxdepth 1 ${
        lib.concatMapStringsSep " " (n: "! -name ${n}") trek-pkg.stateLinks
      } -exec rm -rf {} +
      find ${trek-runtime} -mindepth 1 -maxdepth 1 ! -name server -exec rm -rf {} +
      for entry in ${trek-pkg}/lib/trek/*; do
        [ "$(basename "$entry")" = server ] && continue
        ln -s "$entry" ${trek-runtime}/"$(basename "$entry")"
      done
      for entry in ${trek-pkg}/lib/trek/server/*; do
        ln -s "$entry" ${trek-runtime}/server/"$(basename "$entry")"
      done
      # Real and writable, not a link (see passthru.stateLinks).
      rm -f ${trek-runtime}/server/dist
      cp -r ${trek-pkg}/lib/trek/server/dist ${trek-runtime}/server/dist
      chmod -R u+w ${trek-runtime}/server/dist
      ${lib.concatMapStringsSep "\n" (name: ''
        mkdir -p ${trek.dir}/${name}
        ln -sfn ${trek.dir}/${name} ${trek-runtime}/server/${name}
      '') trek-pkg.stateLinks}

      # Copied, not linked: discovery skips realpaths outside the plugins root.
      rm -rf ${trek-plugins-dir}
      install -d -m 0750 ${trek-plugins-dir}
      while read -r id path; do
        cp -r "$path" ${trek-plugins-dir}/"$id"
        chmod -R u+w ${trek-plugins-dir}/"$id"
      done < ${pkgs.writeText "trek-plugins" (lib.concatMapStrings (p: "${p.id} ${p.src}\n") trek-plugins)}

      umask 077
      # Managed mode insists the at-rest key arrive by env rather than be found in
      # the data volume. It is the key TREK already persisted (any other would
      # orphan every stored secret), so it stays state, minted here only once.
      [ -s ${trek-encryption-key} ] || ${lib.getExe pkgs.openssl} rand -hex 32 > ${trek-encryption-key}
      # Env vars, not the database: TREK reads these ahead of any stored key.
      { echo "ENCRYPTION_KEY=$(cat ${trek-encryption-key})"
        echo "OIDC_CLIENT_SECRET=$(cat ${trek.auth.clients.trek.secret.credential})"
        echo "UNSPLASH_ACCESS_KEY=$(cat ${trek.secrets.unsplash-key.credential})"
        echo "PLACES_API_KEY=$(cat ${trek.secrets.maps-key.credential})"
        echo "MAPBOX_ACCESS_TOKEN=$(cat ${trek.secrets.mapbox-token.credential})"
      } > ${trek-secrets-env}

      ${lib.getExe pkgs.nodejs} ${trek-reconcile} ${trek-secrets-env}
    '';
    serviceConfig = {
      User = "trek";
      Group = "trek";
      ExecStart = lib.getExe trek-pkg;
      Restart = "on-failure";
      RestartSec = 10;
      StateDirectory = "trek trek/runtime trek/runtime/server";
      RuntimeDirectory = "trek";
      RuntimeDirectoryMode = "0700";
      WorkingDirectory = "${trek-runtime}/server";
      EnvironmentFile = "-${trek-secrets-env}";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      RestrictSUIDSGID = true;
      LimitNOFILE = 65536;
    };
  };

  users.users.trek = {
    isSystemUser = true;
    group = "trek";
  };

  users.groups.trek = { };
}
