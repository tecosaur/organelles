{ config, lib, pkgs, ... }:

# Runs only beside the primary, as a Login With Device approval has to reach the
# process holding the WebSocket that waits for it. Attachments and Sends stay on
# the host that received them.

let
  app = config.site.apps.vaultwarden;
in {
  config = lib.mkIf config.site.databases.may-serve {
    site.apps.vaultwarden.enabled = true;

    services.vaultwarden = {
      enable = true;
      dbBackend = "postgresql";
      config = {
        DOMAIN = app.url;
        # PGHOST and PGPORT give the primary, and ident signs in the system user
        DATABASE_URL = "postgresql://vaultwarden@/vaultwarden";
        ROCKET_ADDRESS = "::";
        ROCKET_PORT = app.port;
        # Vaultwarden appends .pem. If hosts had different keys, each failover would sign everyone out.
        RSA_KEY_FILENAME = lib.removeSuffix ".pem" app.secrets."rsa_key.pem".credential;
        SIGNUPS_ALLOWED = false;
        # Authelia guards the admin page instead
        DISABLE_ADMIN_TOKEN = true;
        IP_HEADER = "X-Forwarded-For";
        TEMPLATES_FOLDER = toString (pkgs.writeTextDir "scss/user.vaultwarden.scss.hbs"
          (import ./theme.nix { inherit (config.site) accent; }));
        SSO_ENABLED = true;
        # the master password still works if Authelia is down
        SSO_ONLY = false;
        SSO_AUTHORITY = config.site.apps.authelia.url;
        SSO_CLIENT_ID = "vaultwarden";
        SSO_CLIENT_SECRET_FILE = app.auth.clients.vaultwarden.secret.credential;
        # no refresh token, so no consent page, and sessions outlast Authelia
        SSO_AUTH_ONLY_NOT_SESSION = true;
        SMTP_HOST = config.site.mail.connections.vaultwarden.host;
        SMTP_PORT = config.site.mail.connections.vaultwarden.port;
        SMTP_SECURITY = "off";
        SMTP_FROM = config.site.mail.connections.vaultwarden.from;
        SMTP_FROM_NAME = "Vaultwarden on ${config.site.domain}";
      };
    };

    services.authelia.instances.main.settings.access_control.rules = [
      {
        domain = app.domain;
        policy = "two_factor";
        subject = [ "group:${app.groups.admin}" ];
      }
      {
        domain = app.domain;
        policy = "deny";
      }
    ];

    services.caddy.virtualHosts.${app.domain}.extraConfig = ''
      handle /admin* {
          import auth
          ${config.site.proxy app}
      }
    '';
  };
}
