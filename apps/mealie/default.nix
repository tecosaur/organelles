{ config, lib, pkgs, ... }:

let
  app = config.site.apps.mealie;
  mealie-user = "mealie";
  darkenHex = hex: let
    channels = map (start: lib.fromHexString (builtins.substring start 2 hex)) [ 1 3 5 ];
    mean = lib.foldl' builtins.add 0 channels / 3.0;
    darken = channel: builtins.floor (channel * 0.5 + mean * 0.2);
  in
    "#" + lib.concatMapStrings (channel: lib.fixedWidthString 2 "0" (lib.toLower (lib.toHexString (darken channel)))) channels;
in {
  site.apps.mealie.enabled = true;

  services.mealie = {
    enable = true;
    port = app.port;
    settings = {
      ALLOW_SIGNUP = "false";
      MAX_WORKERS = 1;
      WEB_CONCURRENCY = 1;
      BASE_URL = app.url;
      TOKEN_TIME = 2200;
      DB_ENGINE = "postgres";
      DATA_DIR = app.dir;
      CRF_MODEL_PATH = "${app.dir}/model.crfmodel";
      POSTGRES_URL_OVERRIDE = "postgresql://${mealie-user}:@localhost/${mealie-user}?host=/run/postgresql";
      OIDC_AUTH_ENABLED = "true";
      OIDC_AUTO_REDIRECT = "true";
      OIDC_CLIENT_ID = "mealie";
      OIDC_CONFIGURATION_URL = "${config.site.apps.authelia.url}/.well-known/openid-configuration";
      OIDC_SIGNUP_ENABLED = "true";
      OIDC_ADMIN_GROUP = app.groups.admin;
      DEFAULT_GROUP = "Family";
      DEFAULT_HOUSEHOLD = "Unsorted";
      THEME_LIGHT_PRIMARY = config.site.accent.primary;
      THEME_LIGHT_SECONDARY = darkenHex config.site.accent.primary;
      THEME_DARK_PRIMARY = config.site.accent.primary;
      THEME_DARK_SECONDARY = darkenHex config.site.accent.primary;
      LOG_LEVEL = "DEBUG";
    } // lib.optionalAttrs config.site.apps.llm.enabled {
      OPENAI_BASE_URL = "${config.site.apps.llm.url}/v1";
      OPENAI_MODEL = "llm";
      OPENAI_API_KEY_FILE = config.site.apps.llm.secrets.api-key.credentials.mealie;
      OPENAI_WORKERS = "1";
    };
    credentialsFile = app.secrets.credentials-env.decrypted;
  };

  systemd.services.mealie = {
    after = [ "postgresql.service" ];
    requires = [ "postgresql.service" ];
    serviceConfig.ExecStart = lib.mkForce (pkgs.writeShellScript "mealie-start" ''
      export OIDC_CLIENT_SECRET="$(< ${app.auth.clients.mealie.secret.credential})"
      exec ${lib.getExe config.services.mealie.package}
    '');
    serviceConfig.User = mealie-user;
    serviceConfig.DynamicUser = lib.mkForce false;
  };

  services.postgresql = {
    enable = true;
    ensureDatabases = [ mealie-user ];
    ensureUsers = [
      { name = mealie-user;
        ensureDBOwnership = true;
      }
    ];
  };

  users.users.${mealie-user} = {
    group = mealie-user;
    isSystemUser = true;
  };
  users.groups.${mealie-user} = {};
}
