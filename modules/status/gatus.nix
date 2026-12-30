{ config, lib, pkgs, ... }:

# Gatus runs beside the Postgres primary alone, as two instances sharing one
# database would record every result twice. Every row comes from plan.nix, and
# gatus-aggregator pushes their results.

let
  inherit (config.site) domain;
  app = config.site.apps.gatus;
  # Gatus reads every file here
  config-dir = "/var/lib/gatus/config";
  status = import ./plan.nix { inherit config lib; };
in {
  config = lib.mkIf config.site.databases.may-serve {
    site.apps.gatus.enabled = true;

    services.gatus = {
      enable = true;
      settings = {
        web.port = app.port;
        # PGHOST and PGPORT name the primary. The mesh encrypts, and lib/pq, unlike
        # libpq, refuses a server without TLS unless told
        storage = {
          type = "postgres";
          path = "user=gatus dbname=gatus sslmode=disable";
        };
        alerting.ntfy = {
          url = status.alert-url;
          topic = "\${GATUS_ALERT_TOPIC}";
          priority = 4;
        };
        inherit (status) external-endpoints;
        # Gatus requires one endpoint it polls itself, and nothing else watches this
        endpoints = [ {
          group = status.gatus-group;
          name = "Alert delivery";
          url = "${status.alert-url}/v1/health";
          interval = "5m";
          conditions = [ "[STATUS] == 200" "[BODY].healthy == true" ];
          ui.hide-url = true;
        } ];
        ui = {
          title = "Status of ${domain}";
          description = "Live health of the machines and services running ${domain}.";
          header = domain;
          dashboard-heading = "Status";
          dashboard-subheading = "Live health of the machines and services running ${domain}.";
          logo = "/brand/logo.svg";
          link = "https://${domain}";
          favicon.default = "/brand/favicon.svg";
          buttons = [
            { name = "Home"; link = "https://${domain}"; }
            { name = "Services"; link = "https://${domain}/services"; }
          ];
          custom-css = import ./theme.nix { inherit (config.site) accent; };
          default-sort-by = "group";
          # false follows the visitor's own preference
          dark-mode = false;
        };
      };
    };

    users.users.gatus = {
      isSystemUser = true;
      group = "gatus";
    };
    users.groups.gatus = { };

    systemd.tmpfiles.settings."10-gatus-config" = {
      ${config-dir}.d = { user = "gatus"; group = "gatus"; mode = "0755"; };
      "${config-dir}/00-site.yaml"."L+".argument = "${config.services.gatus.configFile}";
      # may be left from before the aggregator served the announcement
      "${config-dir}/50-announcement.yaml".r = { };
    };

    systemd.services.gatus = {
      environment.GATUS_CONFIG_PATH = lib.mkForce config-dir;
      restartTriggers = [ config.services.gatus.configFile ];
      # Gatus exits when its database is unreachable
      startLimitIntervalSec = 0;
      serviceConfig = {
        # peer authentication needs the system user the database is named for
        DynamicUser = lib.mkForce false;
        ExecStart = lib.mkForce (pkgs.writeShellScript "gatus-start" ''
          GATUS_PUSH_TOKEN="$(< ${app.secrets.push.credentials.gatus})"
          GATUS_ALERT_TOPIC="$(< ${app.secrets.alert-topic.credentials.gatus})"
          export GATUS_PUSH_TOKEN GATUS_ALERT_TOPIC
          exec ${lib.getExe config.services.gatus.package}
        '');
        RestartSec = "10s";
      };
    };

    services.caddy.virtualHosts.${app.domain}.extraConfig = ''
      @push path /api/v1/endpoints/*/external
      respond @push 403
      # The page reads its announcement here: from the aggregator beside Gatus, which serves it
      # without Gatus reloading, else from Gatus itself, without one
      @config path /api/v1/config
      handle @config {
          ${config.site.databases.primary-proxy [ status.announcement-port app.port ]}
      }
      handle_path /brand/* {
          root * ${config.site.assets}/site-root
          file_server
      }
    '';
  };
}
