{ config, lib, pkgs, ... }:

# The status page: Gatus on the primary, fed by gatus-aggregator from every
# host. Rows come from site.apps and from the site.status.units other modules
# declare; those here have no module of their own.

{
  imports = [ ./gatus.nix ./gatus-aggregator.nix ];

  site.status.units = [ {
    id = "system-units";
    name = "All system units";
    # Always active, so the check always runs
    unit = "multi-user.target";
    command = [ (lib.getExe (pkgs.writeShellApplication {
      name = "failed-units";
      runtimeInputs = [ config.systemd.package ];
      text = ''
        failed=$(systemctl --failed --plain --no-legend | cut -d' ' -f1 | paste -sd' ')
        [ -z "$failed" ] || { echo "$failed"; exit 1; }
      '';
    })) ];
  } ]
    ++ lib.optional config.services.caddy.enable { id = "caddy"; name = "Caddy"; unit = "caddy.service"; }
    ++ lib.optional config.services.postgresql.enable {
      id = "postgresql";
      name = "Local Postgres";
      unit = "postgresql.service";
      command = [ "${config.services.postgresql.package}/bin/pg_isready" "--quiet"
                  "--host=/run/postgresql" "--port=${toString config.services.postgresql.settings.port}"
                  "--dbname=postgres" ];
    };
}
