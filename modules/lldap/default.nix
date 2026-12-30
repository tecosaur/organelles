{ config, lib, pkgs, site-lib, ... }:

let
  app = config.site.apps.lldap;
  lldap-user = "lldap";
  # Its OIDC policy and homepage guide check all an app's groups, its forward-auth rule those it names
  checked-groups = app: let inherit (app.auth) access; in
    lib.optionals (app.auth.policy != null || app.guide != null) (site-lib.groups-of app)
    ++ (if access == null then [ ]
      else if access.subject == null then site-lib.groups-of app
      else map (lib.removePrefix "group:") (lib.filter (lib.hasPrefix "group:") access.subject));
  site-groups = lib.unique (lib.concatMap checked-groups (lib.filter (app: app.enabled) (lib.attrValues config.site.apps))
    ++ lib.filter (group: group != null) (lib.mapAttrsToList (_: domain: domain.group) config.site.mail.domains)
    ++ app.standalone-groups);
in {
  site.apps.lldap.enabled = true;

  services.lldap = {
    enable = true;
    settings = {
      ldap_base_dn = app.base-dn;
      ldap_port = app.ports.ldap.port;
      http_port = app.port;
      ldap_user_dn = app.admin-user;
      ldap_user_email = "lldap-admin@${config.site.domain}";
      ldap_user_pass_file = app.secrets.admin-password.credentials.lldap;
      force_ldap_user_pass_reset = "always";
    };
    environment = {
      LLDAP_JWT_SECRET_FILE = app.secrets.jwt.credential;
      LLDAP_KEY_SEED_FILE = app.secrets.key-seed.credential;
    };
  };

  systemd.services.lldap = {
    # LLDAP ignores libpq's variables, which primary-env sets, so the URL has to include the host
    script = lib.mkBefore ''
      export LLDAP_DATABASE_URL="postgresql://${lldap-user}@$PGHOST:$PGPORT/${lldap-user}"
    '';
    serviceConfig = {
      # Otherwise it counts as started before it listens, and Authelia's startup check fails
      ExecStartPost = pkgs.writeShellScript "lldap-listening" ''
        until (: </dev/tcp/localhost/${toString app.ports.ldap.port}) 2>/dev/null; do
          kill -0 "$MAINPID" || exit 1 # it exited, and is to be restarted rather than waited for
          sleep 0.5
        done
      '';
      Restart = "on-failure";
      RestartSec = 5;
    };
  };

  # Only the groups: who is in them is set in LLDAP
  systemd.services.lldap-groups = {
    description = "Sync LLDAP's groups with those the site names";
    wantedBy = [ "lldap.service" ];
    after = [ "lldap.service" ];
    bindsTo = [ "lldap.service" ];
    environment = {
      LLDAP_URL = "http://localhost:${toString app.port}";
      ADMIN_USER = app.admin-user;
      DECLARED_GROUPS = builtins.toJSON site-groups;
      PRUNE_GROUPS = lib.boolToString app.prune-groups;
    };
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe (pkgs.writeShellApplication {
        name = "lldap-sync-groups";
        runtimeInputs = [ pkgs.curl pkgs.jq ];
        # GraphQL and jq variables are single-quoted on purpose
        excludeShellChecks = [ "SC2016" ];
        text = builtins.readFile ./sync-groups.sh;
      });
      DynamicUser = true;
    };
  };

  users.users.${lldap-user} = {
    group = lldap-user;
    isSystemUser = true;
  };
  users.groups.${lldap-user} = {};
}
