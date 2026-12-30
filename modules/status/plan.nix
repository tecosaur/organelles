{ config, lib }:

# The status page's rows, and this host's gatus-aggregator plan. Gatus's
# configuration comes from here too, so they cannot disagree about a row.
# Gatus sorts groups by name: "Hosts", "Services", then each "Services on <host>".

let
  inherit (config.site) domain hosts dns;
  gatus = config.site.apps.gatus;
  # Not the site's own ntfy, as an alert about the host running it must still arrive
  alert-url = "https://ntfy.sh";
  # In seconds; unchanged rows are pushed every minute
  default-heartbeat = 180;
  # each reporter's planned transitions
  conditions-port = config.site.ports.status-conditions.port;
  # the aggregator's answer to the page's /api/v1/config
  announcement-port = config.site.ports.status-announcement.port;
  # apps with something to observe; one beside the primary is watched only on
  # the preferred host
  apps = lib.sort (a: b: a.name < b.name) (map
    (app: if app.followsPrimary
      then app // { hosts = lib.filter (host: host == config.site.databases.primary) app.hosts; }
      else app)
    (lib.filter
      (app: app.enabled && app.hosts != [ ] && (app.service != null || app.health != null))
      (lib.mapAttrsToList (id: app: app // { inherit id; }) config.site.apps)));
  # public names are checked from another host, so a lone host has none
  is-public = app: lib.length hosts > 1 && lib.any (host: lib.elem app.subdomain (dns.served.${host} or [ ])) app.hosts;
  grace = app: if app.health == null then null else app.health.startupGrace;
  units = lib.concatMap (host: map (unit: unit // { inherit host; }) (config.site.status.fleet-units.${host} or [ ])) hosts;
  local-group = host: "Services on ${host}";
  gatus-group = local-group config.site.databases.primary;
  rows =
    [ { group = gatus-group; name = "Alert aggregator"; role = "alerting"; } ]
    ++ map (host: { group = "Hosts"; name = host; role = "host"; inherit host; }) hosts
    ++ lib.concatMap (app:
      lib.optional (is-public app) { group = "Services"; name = app.name; role = "service"; app = app.id; }
      ++ map (host: {
        group = local-group host; name = app.name; role = "local"; app = app.id; inherit host;
        # a starting run pushes nothing, so its silence must outlast its grace
        heartbeat = if grace app == null then default-heartbeat else lib.max default-heartbeat (grace app + 60);
      }) app.hosts) apps
    ++ map (unit: { group = local-group unit.host; inherit (unit) name host; role = "unit"; unit = unit.id; }) units;
in {
  inherit alert-url announcement-port gatus-group;

  external-endpoints = map (row: {
    inherit (row) group name;
    token = "\${GATUS_PUSH_TOKEN}";
    heartbeat.interval = "${toString (row.heartbeat or default-heartbeat)}s";
  } // lib.optionalAttrs (row.role == "alerting") {
    # Gatus sends this itself, as the aggregator sends every other alert
    alerts = [ {
      type = "ntfy";
      failure-threshold = 1;
      success-threshold = 1;
      send-on-resolved = true;
      description = "the status aggregator has stopped, so no other alerts are being sent";
    } ];
  }) rows;

  plan = {
    host = config.site.server.host;
    inherit hosts;
    host_domain = "${dns.host-domain}.${domain}";
    gatus = {
      endpoints = lib.genAttrs hosts (host: "http://${host}.internal:${toString gatus.port}");
      local = "http://127.0.0.1:${toString gatus.port}";
      token_file = gatus.secrets.push.credential-name;
    } // lib.optionalAttrs config.site.databases.may-serve {
      announcements_file = "/var/lib/gatus-aggregator/announcement.json";
      config_listen = "[::]:${toString announcement-port}";
    };
    dns_pooler_status = lib.optionalString (config.site.ports ? dns-pooler-status)
      "http://127.0.0.1:${toString config.site.ports.dns-pooler-status.port}/status";
    conditions = {
      listen = "[::]:${toString conditions-port}";
      peers = lib.genAttrs (lib.remove config.site.server.host hosts)
        (host: "http://${host}.internal:${toString conditions-port}");
      local = "http://127.0.0.1:${toString conditions-port}";
    };
    alerts = [ { url = alert-url; topic_file = gatus.secrets.alert-topic.credential-name; } ];
    apps = map (app: lib.filterAttrs (_: v: v != null) {
      inherit (app) id name hosts port;
      public_name = if is-public app then app.domain else null;
      unit = if app.service == null then null else "${app.service}.service";
      health = if app.health == null || app.health.path == null then null else lib.filterAttrs (_: v: v != null) {
        inherit (app.health) path status body;
      };
      startup_grace_seconds = grace app;
    }) apps;
    units = map (unit: lib.filterAttrs (_: v: v != null && v != [ ]) {
      inherit (unit) id name host kind unit command;
    }) units;
    rows = map (row: builtins.removeAttrs row [ "heartbeat" ]) rows;
  };
}
