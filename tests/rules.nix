# Rules that every host's configuration must follow. Each returns a list of problems
{ lib }:

config:

let
  this-host = config.site.server.host;
  services = lib.filterAttrs (_: service: service.enable) config.systemd.services;
  apps = lib.filterAttrs (_: app: app.enabled && lib.elem this-host app.hosts) config.site.apps;
  each = attrs: broken: lib.concatLists (lib.mapAttrsToList broken attrs);
  text-of = service: lib.concatStringsSep "\n" [ service.script (builtins.toJSON [ service.serviceConfig service.environment ]) ];
  tmpfiles = map (rule: lib.filter (part: part != "") (lib.splitString " " (lib.replaceStrings [ "'" "\"" ] [ "" "" ] rule))) config.systemd.tmpfiles.rules;
  tmpfile-settings = lib.concatMap (lib.mapAttrsToList (path: types: { inherit path types; })) (lib.attrValues config.systemd.tmpfiles.settings);
  vhost = app: (config.services.caddy.virtualHosts.${app.domain} or { extraConfig = ""; }).extraConfig;
  # tmpfiles.d(5) allows a ":" or "~" prefix on a mode
  mode-of = mode: lib.last (lib.strings.match "([:~]*)([0-7]+|-)" mode);
in {
  # The hosts of a listener are found in a first evaluation, which can differ from the final one
  listeners-hosts = each config.site.ports (name: listener: let
    runs = services ? ${listener.unit};
    named = lib.elem this-host listener.hosts;
  in lib.optional (listener.unit != null && runs != named)
    "${name}: ${listener.unit} ${if runs then "runs here, but its listener does not include this host" else "does not run here, but its listener includes this host"}");

  # Confinement only covers listeners in site.listeners, which leaves out those of disabled apps
  listeners-resolved = let resolved = map (listener: listener.port) (lib.filter (listener: lib.elem this-host listener.hosts) config.site.listeners);
  in each config.site.apps (name: app: each app.ports (port-name: listener:
    lib.optional (listener.exposure != "public" && listener.unit != null && services ? ${listener.unit} && listener.hosts != null
        && lib.elem this-host listener.hosts && !lib.elem listener.port resolved)
      "${name}-${port-name}: ${listener.unit} listens on ${toString listener.port} outside confinement"));

  clients-reach = lib.concatMap (listener: let
    remote = lib.subtractLists listener.hosts (lib.unique (lib.concatLists (lib.attrValues listener.clients)));
  in lib.optional (listener.hosts != [ ] && listener.exposure == "local" && remote != [ ])
    "${listener.name}: has clients on ${toString remote}, but is only accessible on ${toString listener.hosts}") config.site.listeners;

  sandbox-paths = let
    made = lib.concatLists [
      (map (rule: lib.elemAt rule 1) (lib.filter (rule: lib.match "[dDvqQLCf].*" (lib.head rule) != null) tmpfiles))
      (map (setting: setting.path) tmpfile-settings)
      (lib.attrNames config.fileSystems)
      (lib.mapAttrsToList (_: user: user.home) (lib.filterAttrs (_: user: user.createHome) config.users.users))
      (each services (_: service: each { StateDirectory = "lib"; CacheDirectory = "cache"; LogsDirectory = "log"; } (option: at:
        map (dir: "/var/${at}/${lib.head (lib.splitString ":" dir)}")
          (lib.concatMap (lib.splitString " ") (lib.toList (service.serviceConfig.${option} or [ ]))))))
    ];
    given = path: lib.any (prefix: path == prefix || lib.hasPrefix "${prefix}/" path) [ "/nix" "/run" "/dev" "/proc" "/sys" "/tmp" "/etc" "/home" "/root" "/var/run" ]
      || lib.elem path [ "/" "/var" "/var/lib" "/var/cache" "/var/log" "/var/tmp" "/usr" "/bin" "/boot" "/srv" ];
    # parent directories are created too
    exists = path: given path || lib.any (known: known == path || lib.hasPrefix "${path}/" known) made;
    paths = service: option: lib.filter (path: lib.hasPrefix "/" path && !lib.hasInfix "%" path)
      (map (path: lib.removeSuffix "/" (lib.head (lib.splitString ":" (toString path)))) (lib.toList (service.serviceConfig.${option} or [ ])));
    # systemd ignores a writable path inside another
    outermost = paths: lib.filter (path: !lib.any (other: lib.hasPrefix "${other}/" path) paths) paths;
    named = service: lib.concatMap (paths service) [ "BindPaths" "BindReadOnlyPaths" "ReadOnlyPaths" "WorkingDirectory" ]
      ++ outermost (paths service "ReadWritePaths");
  in each services (name: service: map (path: "${name}: needs ${path}, which nothing creates")
    (lib.filter (path: !exists path) (lib.unique (named service))));

  # network-online.target does not wait for wg0
  mesh-order = let
    address = config.site.mesh.addresses.${this-host};
    listens-on-mesh = name: lib.any (listener: listener.unit == name && listener.exposure == "mesh" && lib.elem this-host listener.hosts) config.site.listeners;
    waits = service: lib.elem "wg0-online.service" service.after;
    follows = service: waits service || lib.any (unit: let name = lib.removeSuffix ".service" unit; in services ? ${name} && waits services.${name}) service.after;
  in each services (name: service: lib.optional ((listens-on-mesh name || lib.hasInfix address (text-of service)) && !follows service)
    "${name}: uses the mesh address, but is not ordered after wg0-online");

  units-exist = let
    # provided by systemd
    systemd-units = map (name: "${name}.target") [ "basic" "graphical" "multi-user" "network" "network-online" "network-pre" "nss-lookup" "nss-user-lookup" "sockets" "sysinit" "time-set" "time-sync" "timers" ]
      ++ [ "systemd-sysusers.service" "systemd-tmpfiles-setup.service" ];
    kinds = { inherit (config.systemd) targets timers sockets paths slices; services = config.systemd.services; };
    known = lib.concatLists (lib.mapAttrsToList (kind: units: map (name: "${name}.${lib.removeSuffix "s" kind}") (lib.attrNames units)) kinds)
      ++ lib.attrNames config.systemd.units ++ systemd-units ++ lib.attrNames (import ./exceptions.nix).units;
    template = unit: let at = lib.match "([^@]+@)[^.]+(\\..+)" unit; in if at == null then unit else lib.concatStrings at;
    exists = unit: lib.any (suffix: lib.hasSuffix suffix unit) [ ".mount" ".device" ".swap" ".slice" ] || lib.elem unit known || lib.elem (template unit) known;
  in each services (name: service: map (unit: "${name}: refers to ${unit}, which does not exist")
    (lib.filter (unit: !exists unit) (lib.unique (lib.concatMap (option: service.${option}) [ "after" "wants" "requires" "bindsTo" "partOf" ]))));

  paths-restart = each config.systemd.paths (name: path: let service = lib.removeSuffix ".service" (path.pathConfig.Unit or name); in
    lib.optional (services ? ${service} && services.${service}.serviceConfig.Type or "simple" != "oneshot" && services.${service}.stopIfChanged)
      "${service}: is started by a path unit, so the old version may keep running after a switch; set stopIfChanged = false");

  signed-in = let excused = (import ./public.nix).without-sign-in; in each apps (name: app: let
    guarded = lib.hasInfix "import auth" (vhost app);
  in lib.optional (app.auth.access != null && !guarded) "${name}: restricts access, but its virtual host does not import auth"
    ++ lib.optional (config.services.caddy.virtualHosts ? ${app.domain} && app.auth.clients == { } && !guarded && !excused ? ${name})
      "${name}: is accessible without signing in");

  # LLDAP groups that are not declared are deleted
  groups-made = lib.optionals (services ? lldap-groups) (let
    declared = builtins.fromJSON services.lldap-groups.environment.DECLARED_GROUPS;
  in each (lib.filterAttrs (_: app: app.enabled && (app.auth.policy != null || (app.auth.access != null && app.auth.access.subject == null))) config.site.apps) (name: app:
    map (group: "${name}: group ${group} is not declared in LLDAP") (lib.subtractLists declared
      ([ app.groups.primary ] ++ app.groups.extra ++ lib.optional (app.groups.admin != null) app.groups.admin))));

  # Without a unit, a check has no startup grace period and alerts on every deploy
  health-units = each apps (name: app: lib.optional (app.health != null && !(app.service != null && services ? ${app.service}))
    "${name}: has a health check, but no unit on this host");

  # Only /data is kept when reinstalling
  state-kept = lib.optionals (config.fileSystems ? "/data") (let
    kept = map (mount: mount.where) (lib.filter (mount: lib.hasPrefix "/data/" mount.what) config.systemd.mounts);
  in each (lib.filterAttrs (_: app: app.usesStateDir && app.stateSubdirs == null && app.service != null) apps) (name: app: let
    inherit (services.${app.service}) serviceConfig;
    base = "/var/lib/" + lib.optionalString (serviceConfig.DynamicUser or false == true) "private/";
    dirs = lib.concatMap (lib.splitString " ") (lib.toList (serviceConfig.StateDirectory or [ ]));
  in map (dir: "${name}: ${base}${dir} is not on /data") (lib.filter (dir:
    dir != "" && !lib.any (where: lib.hasPrefix where "${base}${dir}" || lib.hasPrefix "${base}${dir}/" where) kept) dirs)));

  public-ports = let
    expected = (import ./public.nix).ports;
    here = [ expected.site ] ++ lib.optional config.site.server.resolver.serve-lan expected.lan-resolver
      ++ lib.attrValues (builtins.intersectAttrs apps expected) ++ lib.attrValues (builtins.intersectAttrs services expected.units)
      ++ lib.attrValues (lib.filterAttrs (name: _: config.site.apps.${name}.enabled) expected.everywhere);
    allowed = protocol: lib.concatMap (opened: opened.${protocol} or [ ]) here;
    compare = protocol: open: map (port: "${protocol} ${toString port} is public, but not listed in tests/public.nix")
      (lib.subtractLists (allowed protocol) open)
      ++ map (port: "${protocol} ${toString port} is not public, but is listed in tests/public.nix") (lib.subtractLists open (allowed protocol));
    inherit (config.networking.firewall) allowedTCPPorts allowedUDPPorts allowedTCPPortRanges allowedUDPPortRanges trustedInterfaces;
  in compare "tcp" (lib.unique allowedTCPPorts) ++ compare "udp" (lib.unique allowedUDPPorts)
    ++ map (range: "ports ${toString range.from} to ${toString range.to} are public") (allowedTCPPortRanges ++ allowedUDPPortRanges)
    ++ map (interface: "the firewall trusts ${interface}") (lib.subtractLists [ "lo" ] trustedInterfaces);

  proxied-names = each apps (name: app: lib.optional (app.proxyable
      && lib.any (listener: listener.exposure == "public" && listener.unit != "caddy") (lib.attrValues app.ports))
    "${name}: has a non-web public port, which a DNS proxy would block; set proxyable = false");

  world-writable = let writable = mode: lib.match "0?[0-7][0-7][2367]" (mode-of mode) != null; in
    map (rule: "tmpfiles: ${lib.elemAt rule 1} is world-writable") (lib.filter (rule: lib.length rule > 2 && lib.match "[dDvqQfFpC].*" (lib.head rule) != null && writable (lib.elemAt rule 2)) tmpfiles)
    ++ lib.concatMap (setting: each setting.types (_: options: lib.optional (writable options.mode) "tmpfiles: ${setting.path} is world-writable")) tmpfile-settings;

  # Setting this option replaces the default
  challenges-ignored = lib.optionals (config.site.dns.provider != "tailscale")
    (map (name: "site.dns.ignore lacks ${name}, so dns-pooler may delete a certificate's challenge")
      (lib.subtractLists config.site.dns.ignore [ "_acme-challenge" "_acme-challenge.*" ]));

  # Updates may disable a feature with only a warning
  warnings = config.warnings;
}
