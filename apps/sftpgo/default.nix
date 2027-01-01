{ config, lib, pkgs, utils, ... }:

let
  app = config.site.apps.sftpgo;
  home-root = "/data/home";
  webdav-prefix = "/dav";
  admin-user = "admin";
  read-only = [ "list" "download" "copy" ];
  inherit (config.services) immich paperless;
in {
  site.apps.sftpgo.enabled = true;

  site.unfree = [ "sftpgo" ];

  services.sftpgo = {
    enable = true;
    user = "sftpgo";
    group = "users";
    package = pkgs.callPackage ./package.nix { };
    extraReadWriteDirs = [ home-root ];
    dataDir = app.dir;
    # Entries are matched by name, so a renamed one has to be deleted by hand
    loadDataFile = pkgs.writeText "sftpgo-data.json" (builtins.toJSON {
      version = 17;
      folders = [
        { name = "backedup"; mapped_path = "${home-root}/backedup"; }
        { name = "homes"; mapped_path = home-root; }
      ] ++ lib.optional immich.enable { name = "immich"; mapped_path = "${immich.mediaLocation}/library"; }
        ++ lib.optional paperless.enable { name = "paperless"; mapped_path = "${paperless.mediaDir}/documents/archive"; }
        ++ [ { name = "shared"; mapped_path = "${home-root}/shared"; } ];
      event_actions = [ {
        name = "Auto-create users";
        type = 13; # identity provider account check
        options.idp_config.mode = 0; # create or update
        options.idp_config.template_user = builtins.toJSON {
          status = 1;
          username = "{{.Name}}";
          email = "{{.IDPFieldemail}}";
          home_dir = "${home-root}/{{.Name}}";
          permissions = {
            "/" = [ "*" ];
            "/Shared" = read-only;
            "/Shared/{{.IDPFieldname}}" = [ "*" ];
          } // lib.optionalAttrs immich.enable { "/Photos" = read-only; }
            // lib.optionalAttrs paperless.enable { "/Documents/Archive" = read-only; };
          virtual_folders = [
            { name = "homes"; virtual_path = "/Backed up/{{.IDPFieldname}}"; subpath = "{{.Name}}/Backed up/{{.IDPFieldname}}"; }
          ] ++ lib.optional immich.enable { name = "immich"; virtual_path = "/Photos"; subpath = "{{.Name}}"; }
            ++ lib.optional paperless.enable { name = "paperless"; virtual_path = "/Documents/Archive"; subpath = "{{.Name}}"; }
            ++ [
              { name = "shared"; virtual_path = "/Shared"; }
              { name = "shared"; virtual_path = "/Public"; subpath = "{{.IDPFieldname}}"; }
            ];
        };
      } ];
      event_rules = [ {
        name = "Auto-create OIDC user";
        status = 1;
        trigger = 7; # identity provider login
        conditions.idp_login_event = 1; # users, not admins
        actions = [ { name = "Auto-create users"; order = 1; relation_options.execute_sync = true; } ];
      } ];
    });
    settings = {
      common = {
        upload_mode = 2;
        defender.enabled = true;
        proxy_protocol = 1;
        proxy_allowed = [ "127.0.0.1" ];
        proxy_skipped = [ ];
      };
      data_provider = {
        driver = "sqlite";
        name = "sftpgo.db";
        create_default_admin = true;
        password_hashing = {
          algo = "argon2id";
          argon2_options = {
            memory = 65536;
            iterations = 3;
            parallelism = 4;
          };
        };
        password_caching = true;
      };
      webdavd.bindings = [
        {
          address = "127.0.0.1";
          port = app.ports.webdav.port;
          prefix = webdav-prefix;
          client_ip_proxy_header = "X-Forwarded-For";
          proxy_allowed = [ "127.0.0.1" ];
        }
      ];
      sftpd.bindings = [
        {
          port = app.ports.sftp.port;
          address = "0.0.0.0";
        }
      ];
      httpd.bindings = [
        {
          address = "127.0.0.1";
          enable_https = false;
          port = app.port;
          client_ip_proxy_header = "X-Forwarded-For";
          enable_web_admin = true;
          enable_web_client = true;
          enable_rest_api = true;
          enabled_login_methods = 6; # 0 = Anything, 1 = OIDC Admin, 2 = OIDC User, 4 = Form Admin, 8 = Form User
          proxy_allowed = [ "127.0.0.1" ];
          oidc = {
            client_id = "sftpgo";
            client_secret_file = app.auth.clients.sftpgo.secret.credential;
            config_url = config.site.apps.authelia.url;
            redirect_base_url = app.url;
            scopes = [ "openid" "email" "profile" "groups" ];
            query_userinfo = true;
            username_field = "preferred_username";
            custom_fields = [ "name" "email" ];
          };
          branding = {
            web_client = {
              name = config.site.domain;
              short_name = "Files Web";
            };
            web_admin.short_name = "Files Admin";
          };
        }
      ];
    };
  };

  users.users.sftpgo.extraGroups = lib.optional immich.enable "immich" ++ lib.optional paperless.enable "paperless";

  # Its unit won't start without this. The colons leave one that exists as it is.
  systemd.tmpfiles.rules = [ "d ${home-root} :0770 :sftpgo :users - -" ];

  services.authelia-online.units = [ "sftpgo" ];
  systemd.services.sftpgo = {
    environment.SFTPGO_LOADDATA_MODE = "0"; # update what already exists
    serviceConfig = {
      ExecStart = lib.mkForce (pkgs.writeShellScript "sftpgo-start" ''
        export SFTPGO_DEFAULT_ADMIN_USERNAME="${admin-user}"
        export SFTPGO_DEFAULT_ADMIN_PASSWORD="$(< ${app.secrets.admin-password.credentials.sftpgo})"
        exec ${lib.getExe' config.services.sftpgo.package "sftpgo"} serve ${utils.escapeSystemdExecArgs config.services.sftpgo.extraArgs}
      '');
      UMask = lib.mkForce "0007";
      Restart = "always";
      RestartSec = 5;
    };
  };

  services.caddy.virtualHosts.${app.domain}.extraConfig =
    ''
    encode
    header -Alt-svc
    @webdav path ${webdav-prefix} ${webdav-prefix}/*
    handle @webdav {
        reverse_proxy 127.0.0.1:${toString app.ports.webdav.port}
    }
    '';
}
