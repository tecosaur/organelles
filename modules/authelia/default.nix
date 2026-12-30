{ config, lib, pkgs, ... }:

let
  authelia = config.site.apps.authelia;
  authelia-user = "authelia";
  lldap = config.site.apps.lldap;
  inherit (config.site) databases ports;
  inherit (config.site.ha) voters;
  this-host = config.site.server.host;
  sends-mail = config.site.mail.domains != { } || config.site.mail.relay != null;
  sentinels = map (host: { host = "${host}.internal"; port = ports.ha-sentinel.port; })
    (lib.optional (lib.elem this-host voters) this-host ++ lib.remove this-host voters);
  # this host's own instance by socket, where it runs one, then the rest
  postgres = let hosts = databases.servers.hosts; in
    lib.optional (lib.elem this-host hosts) "unix://${databases.servers.postgres.socket-dir}/.s.PGSQL.${toString ports.postgres.port}"
    ++ map (host: "tcp://${host}.internal:${toString ports.postgres.port}") (lib.remove this-host hosts);
in {
  imports = [ ./apps.nix ];

  site.apps.authelia.enabled = true;

  assertions = [ {
    assertion = lldap.enabled;
    message = "authelia: LLDAP is required, but no host runs it; add the lldap module to the same host";
  } ];

  services.authelia.instances.main = {
    enable = true;
    user = authelia-user;
    group = authelia-user;
    # loaded as credentials by the authelia module itself
    secrets = let secrets = authelia.secrets; in {
      jwtSecretFile = secrets.jwt.decrypted;
      sessionSecretFile = secrets.session.decrypted;
      storageEncryptionKeyFile = secrets.storage.decrypted;
    };
    settings = {
      theme = "auto";
      server = {
        address = "tcp://:${toString authelia.port}";
        # With real files in place of symlinks
        asset_path = pkgs.runCommand "authelia-assets" {} ''
          mkdir -p $out
          cp -rL ${config.site.assets}/authelia/* $out
        '';
      };
      session = {
        cookies = [
          ({
            domain = config.site.domain;
            authelia_url = authelia.url;
            default_redirection_url = "https://${config.site.domain}/reload";
          })
        ];
        redis = if databases.replicated then {
          inherit (lib.head sentinels) host port;
          high_availability = {
            sentinel_name = "ha";
            nodes = lib.tail sentinels;
            route_by_latency = true;
          };
        } else {
          host = "${databases.primary}.internal";
          inherit (ports.valkey) port;
        };
      };
      access_control = {
        default_policy = "deny";
        rules = lib.mkMerge [
          # For the status page's anonymous probes. A path of / is the app itself
          (lib.mkBefore (lib.concatMap (app: lib.optional (app.health != null && !lib.elem app.health.path [ null "/" ]) {
            inherit (app) domain;
            resources = [ "^${lib.escapeRegex app.health.path}$" ];
            policy = "bypass";
          }) (lib.filter (app: app.enabled) (lib.attrValues config.site.apps))))
          (lib.mkAfter [
            {
              domain = "*.${config.site.domain}";
              policy = "one_factor";
            }
          ])
        ];
      };
      password_policy.standard = {
        enabled = true;
        min_length = 12;
      };
      webauthn = {
        enable_passkey_login = true;
        experimental_enable_passkey_uv_two_factors = true;
        experimental_enable_passkey_upgrade = true;
        selection_criteria = {
          attachment = "platform";
          discoverability = "required";
          user_verification = "preferred";
        };
        attestation_conveyance_preference = "direct";
        filtering.prohibit_backup_eligibility = false;
        metadata = {
          enabled = true;
          cache_policy = "relaxed";
          validate_trust_anchor = true;
          validate_entry = false;
          validate_status = true;
          validate_entry_permit_zero_aaguid = false;
        };
      };
      authentication_backend.ldap = {
        address = "ldap://{{ env \"DB_SERVING\" }}.internal:${toString lldap.ports.ldap.port}";
        base_dn = lldap.base-dn;
        users_filter = "(&({username_attribute}={input})(objectClass=person))";
        groups_filter = "(member={dn})";
        # From the base, the group filter would reach users too, whose missing member LLDAP warns of
        additional_groups_dn = "ou=groups";
        user = "uid=${lldap.admin-user},ou=people,${lldap.base-dn}";
      };
      storage.postgres = {
        address = lib.head postgres;
        servers = map (address: { inherit address; }) (lib.tail postgres);
        database = authelia-user;
        username = authelia-user;
      };
      # Stalwart waits on Authelia
      notifier.disable_startup_check = true;
      # Neither mail server nor relay: the operator reads its codes here
      notifier.filesystem = lib.mkIf (!sends-mail) { filename = "/var/lib/authelia-main/notifications.txt"; };
      notifier.smtp = let mail = config.site.mail.connections.authelia; in lib.mkIf sends-mail {
        address = "smtp://${mail.host}:${toString mail.port}";
        sender = "${config.site.domain} authentication <${mail.from}>";
        subject = "{title}";
        # over loopback
        disable_require_tls = true;
        disable_starttls = true;
      };
      # Necessary for Caddy integration
      # See https://www.authelia.com/integration/proxies/caddy/#implementation
      server.endpoints.authz.forward-auth.implementation = "ForwardAuth";
    };
    environmentVariables = {
      AUTHELIA_AUTHENTICATION_BACKEND_LDAP_PASSWORD_FILE = lldap.secrets.admin-password.credentials.authelia-main;
      AUTHELIA_SESSION_REDIS_PASSWORD_FILE = config.site.secrets.valkey-default.credentials.authelia-main;
      # passes over hosts that can't take writes
      PGTARGETSESSIONATTRS = "read-write";
      X_AUTHELIA_CONFIG_FILTERS = "template";
    } // lib.optionalAttrs databases.replicated {
      AUTHELIA_SESSION_REDIS_HIGH_AVAILABILITY_SENTINEL_PASSWORD_FILE = config.site.secrets.valkey-default.credentials.authelia-main;
    };
  };

  services.databases.track-primary = [ "authelia-main" ];

  systemd.services.authelia-main = {
    after = [ "lldap.service" ];
    serviceConfig = {
      RuntimeDirectory = "authelia-main";
      EnvironmentFile = [ "-%t/authelia-main/environment" ];
      ExecStartPre = lib.mkBefore [
        # its LDAP check at startup is fatal, and LLDAP may still be starting
        (pkgs.writeShellScript "authelia-await-ldap" ''
          until (: </dev/tcp/"$DB_SERVING".internal/${toString lldap.ports.ldap.port}) 2>/dev/null; do sleep 1; done
        '')
        # failing to download the FIDO metadata is also fatal; use HEAD, as repeated downloads are refused
        (pkgs.writeShellScript "authelia-check-metadata" ''
          ${lib.getExe' pkgs.coreutils "timeout"} 5 ${lib.getExe pkgs.curl} -sfIL -o /dev/null --retry 5 --retry-delay 1 https://mds.fidoalliance.org && exit
          echo "could not download the FIDO metadata; passkeys will not be checked against it until the next start"
          echo AUTHELIA_WEBAUTHN_METADATA_ENABLED=false > "$RUNTIME_DIRECTORY/environment"
        '')
      ];
    };
  };

  users.users.${authelia-user} = {
    group = authelia-user;
    isSystemUser = true;
  };
  users.groups.${authelia-user} = {};

  # Only the API needs the primary, the page being the same from any instance: its port listens on
  # the serving host alone, so the others refuse it and Caddy passes them over
  services.databases.follow-primary-sockets = lib.mkIf databases.may-serve [ "authelia-api" ];
  systemd.sockets.authelia-api = lib.mkIf databases.may-serve {
    description = "Authelia's API, beside the primary";
    listenStreams = [ (toString authelia.ports.api.port) ];
  };
  systemd.services.authelia-api = lib.mkIf databases.may-serve {
    description = "Authelia's API, relayed beside the primary";
    requires = [ "authelia-api.socket" ];
    after = [ "authelia-api.socket" "authelia-main.service" ];
    # it holds the listener too, so it must close with the socket
    partOf = [ "authelia-api.socket" ];
    sandboxed = true;
    serviceConfig = {
      ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString authelia.port}";
      DynamicUser = true;
    };
  };
  services.caddy.virtualHosts.${authelia.domain}.extraConfig = ''
    handle /api/* {
      ${databases.primary-proxy authelia.ports.api.port}
    }
  '';
}
