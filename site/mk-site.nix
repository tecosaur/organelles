# A site's flake outputs: its hosts, how to deploy them, and the checks before that
framework:

{ self
, conf # a folder with hosts.nix and site.nix, or { hosts, site }
, secrets # its encrypted files, laid out as secrets/ here
, modules ? [ ] # folders of its own apps and modules, each replacing any here of the same name
}:

let
  inherit (framework) nixpkgs flake-utils-plus agenix;
  # Ours override the site's, as the modules here rely on them
  inputs = self.inputs // framework // { inherit self; };
  site-lib = import ./lib.nix { inherit (nixpkgs) lib; inherit secrets modules; };
  site-conf = import ./conf.nix conf;
  # What every site needs, each doing nothing where nothing calls for it; a site chooses the rest in
  # its hosts.nix
  core-modules = site-lib.site-modules ++ [ ./. site-conf.settings ] ++ (with site-lib.modules-by-name; [
    agenix.nixosModules.default
    caddy
    databases
    dns-pooler
    high-availability
    mail-relay
    meilisearch
    resolver
    status
    system
    tailscale
    wireguard-mesh
  ]);
  inherit (site-conf.hosts site-lib.modules-by-name) common hosts;
  # Every host evaluated with its real site settings, short of what is
  # computed from all of them, for the facts one host's configuration
  # needs about the others.
  host-systems = nixpkgs.lib.mapAttrs
    (name: setup: (nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = { inherit inputs site-lib; };
      modules = [ flake-utils-plus.nixosModules.autoGenFromInputs ] ++
                core-modules ++ common ++ setup.modules ++
                [ { site = host-site name setup; } ];
    }))
    hosts;
  # every host each app is enabled on, in order
  global-app-hosts = nixpkgs.lib.zipAttrs (nixpkgs.lib.mapAttrsToList (host: sys:
    nixpkgs.lib.mapAttrs (_: _: host)
      (nixpkgs.lib.filterAttrs (_: conf: conf.enabled) sys.config.site.apps))
    host-systems);
  global-port-hosts = nixpkgs.lib.mapAttrs (_: listener:
    nixpkgs.lib.filter (host:
      let services = host-systems.${host}.config.systemd.services;
      in services ? ${listener.unit} && services.${listener.unit}.enable)
      (builtins.attrNames hosts))
    (nixpkgs.lib.filterAttrs (_: listener: listener.hosts == null)
      (builtins.head (builtins.attrValues host-systems)).config.site.ports);
  global-enabled-apps = nixpkgs.lib.concatMapAttrs (host: sys: nixpkgs.lib.mapAttrs (app: conf: {
      enabled = true;
      inherit host;
      hosts = global-app-hosts.${app};
      serviceConfig = if conf.service == null then { } else sys.config.systemd.services.${conf.service}.serviceConfig;
    }) (nixpkgs.lib.filterAttrs (_: conf: conf.enabled) sys.config.site.apps))
    host-systems;
  global-status-units = nixpkgs.lib.mapAttrs (_: sys: sys.config.site.status.units) host-systems;
  # The names each host's Caddy serves, relative to the domain ("@" the
  # apex): a virtual host key may list several addresses, with a scheme or
  # port, and only those under the site domain are ours.
  global-served-names = nixpkgs.lib.mapAttrs (_: sys:
    let
      inherit (nixpkgs) lib;
      domain = sys.config.site.domain;
      relative = address:
        let host = lib.head (lib.splitString ":"
              (lib.removePrefix "https://" (lib.removePrefix "http://" address)));
        in if host == domain then [ "@" ]
           else lib.optional (lib.hasSuffix ".${domain}" host) (lib.removeSuffix ".${domain}" host);
      addresses = key: lib.filter (a: a != "")
        (lib.splitString " " (lib.replaceStrings [ "," ] [ " " ] key));
    in lib.unique (lib.concatMap (key: lib.concatMap relative (addresses key))
      (lib.attrNames sys.config.services.caddy.virtualHosts)))
    host-systems;
  # One host's site settings, everything but what is computed across
  # hosts (global-enabled-apps, dns.served, status.fleet-units, ports).
  host-site = name: setup: {
    server = (setup.server or { }) // { host = name; };
    apps = setup.apps or { };
  };
  # every secret a host installs has its file, and every file a declaration
  secrets-declared = let
    inherit (nixpkgs) lib;
    systems = lib.attrValues self.nixosConfigurations;
    declared = (lib.head systems).config.site.secret-files;
    installed = lib.unique (lib.concatMap (sys: map (secret: secret.file) (lib.attrValues sys.config.age.secrets)) systems);
    files = lib.filter (lib.hasSuffix ".age") (map (lib.removePrefix "${toString secrets}/")
      (map toString (lib.filesystem.listFilesRecursive secrets)));
    problems = map (file: "secrets/${lib.removePrefix "${toString secrets}/" (toString file)}: declared, but there is no such file")
        (lib.filter (file: !builtins.pathExists file) installed)
      ++ map (path: "secrets/${path}: no site.nix declares it") (lib.filter (path: !(declared ? ${path})) files);
  in nixpkgs.legacyPackages.x86_64-linux.runCommand "secrets-declared" { } (if problems == [ ] then "touch $out" else ''
    printf '%s\n' ${lib.escapeShellArgs problems} >&2
    exit 1
  '');
  rules-followed = let
    broken-in = import ./broken-rules.nix { inherit (nixpkgs) lib; };
    problems = nixpkgs.lib.concatMap (system: broken-in system.config) (builtins.attrValues self.nixosConfigurations);
  in nixpkgs.legacyPackages.x86_64-linux.runCommand "rules-followed" { } (if problems == [ ] then "touch $out" else ''
    printf '%s\n' ${nixpkgs.lib.escapeShellArgs problems} >&2
    echo 'If one is intended, add it to site.rule-exceptions.<rule>, with the reason' >&2
    exit 1
  '');
in flake-utils-plus.lib.mkFlake {
  inherit self inputs;

  hosts = (builtins.mapAttrs
    (name: setup: {
      specialArgs = { inherit inputs site-lib; };
      modules = core-modules ++ common ++ setup.modules ++ [ {
        # flake-utils-plus hands every host one shared nixpkgs, which ignores
        # the host's nixpkgs.config; use the instance built with it instead.
        nixpkgs.pkgs = nixpkgs.lib.mkForce host-systems.${name}.pkgs;
        nixpkgs.config = nixpkgs.lib.mkForce { };
        site = nixpkgs.lib.recursiveUpdate (host-site name setup) {
          apps = nixpkgs.lib.recursiveUpdate global-enabled-apps
            (host-site name setup).apps;
          dns.served = global-served-names;
          status.fleet-units = global-status-units;
          ports = nixpkgs.lib.mapAttrs (_: hosts: { inherit hosts; }) global-port-hosts;
        };
      } ];
    })
    hosts);

  minimalConfigurations = builtins.mapAttrs
    (name: setup: import ./minimal.nix { inherit inputs site-lib; } name { modules = common ++ setup.modules; inherit (host-systems.${name}.config) site; })
    hosts;

  deploy.nodes = (builtins.mapAttrs
    (name: _: {
      hostname = self.nixosConfigurations.${name}.config.site.server.deploy-address;
      fastConnection = false;
      profiles.system = {
        sshUser = "admin";
        sshOpts = [ "-S" "none" ];
        path = inputs.deploy-rs.lib.x86_64-linux.activate.nixos self.nixosConfigurations."${name}";
        user = "root";
      };
    })
    hosts);

  outputsBuilder = (channels: {
    devShells.default = channels.nixpkgs.mkShell {
      name = "deploy";
      buildInputs = with channels.nixpkgs; [
        nixVersions.latest
        inputs.deploy-rs.packages.${system}.default
      ];
    };
    apps = nixpkgs.lib.mapAttrs (name: package: { type = "app"; program = "${package}/bin/${name}"; }) (import ./installer.nix {
      pkgs = channels.nixpkgs;
    } // {
      secrets = import ./secrets-tool.nix {
        inherit site-lib;
        pkgs = channels.nixpkgs;
        agenix = agenix.packages.${channels.nixpkgs.stdenv.hostPlatform.system}.default;
        inherit ((builtins.head (builtins.attrValues self.nixosConfigurations)).config) site;
      };
    });
  });

  checks = builtins.mapAttrs (system: deployLib: deployLib.deployChecks self.deploy
    // nixpkgs.lib.optionalAttrs (system == "x86_64-linux") { inherit secrets-declared rules-followed; }) inputs.deploy-rs.lib;
}
