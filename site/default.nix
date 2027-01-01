{ config, options, lib, pkgs, site-lib, ... }:

let
  assets-pkg = pkgs.callPackage ./assets.nix {
    primary = config.site.accent.primary;
    secondary = config.site.accent.secondary;
    inherit (config.site) logo;
    modules-by-name = site-lib.asset-folders;
  };
in {
  imports = [ ./network.nix ./secrets.nix ];

  options.site = {
    domain = lib.mkOption {
      type = lib.types.str;
      description = "Global domain name for the site";
    };
    hosts = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "golgi" "nucleus" ];
      description = ''
        Every host in the site, this one included: those in conf/hosts.nix. A
        host's mesh address is derived from its name alone (see
        site.mesh.subnet), so it needs no more than that to join the mesh.
      '';
    };
    mesh = {
      subnet = lib.mkOption {
        type = lib.types.str;
        default = "fd00:c1de::";
        description = ''
          IPv6 ULA prefix for the inter-node mesh, which must not collide with
          the tailnet. A host takes the address formed by appending the first
          16 bits of the SHA-256 of its name, so an address depends on that one
          name and nothing else: adding, removing or renaming a machine leaves
          every other host's address untouched.
        '';
      };
      addresses = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        readOnly = true;
        default = lib.genAttrs config.site.hosts (name:
          "${config.site.mesh.subnet}${builtins.substring 0 4 (builtins.hashString "sha256" name)}");
        defaultText = lib.literalMD "derived from `site.hosts` and `site.mesh.subnet`";
        description = "Every host's mesh address, by host name";
      };
    };
    private-addresses = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nonEmptyListOf lib.types.str);
      default = { };
      example = { nucleus = [ "100.101.102.103" ]; };
      description = ''
        The addresses of hosts reached only privately, such as over Tailscale,
        by host name. DNS gives these rather than the public ones it detects,
        and what they serve is not proxied.
      '';
    };
    dns = {
      provider = lib.mkOption {
        type = lib.types.enum [ "bunny" "cloudflare" "tailscale" ];
        default = "bunny";
        description = ''
          Who hosts the domain's DNS zone. With tailscale there is none: the
          domain is a tailnet's own name, such as tail1234.ts.net, and apps are
          served in it alone (see modules/tailscale/serve.nix).
        '';
      };
      key = lib.mkOption {
        type = lib.types.attrs;
        readOnly = true;
        default = if config.site.dns.provider == "tailscale"
          then throw "site.dns.provider is tailscale, which does not support adding DNS records, as hosted mail requires; use a domain with another provider"
          else config.site.secrets."${config.site.dns.provider}-dns-key";
        defaultText = lib.literalMD "the `<provider>-dns-key` secret";
        description = "The provider's API key, as a declared secret";
      };
      host-domain = lib.mkOption {
        type = lib.types.str;
        default = "hosts";
        description = ''
          Label under which each host's own record lives, kept current by
          dns-pooler: golgi.hosts.example.com. Deploys and the mesh reach hosts
          by these names.
        '';
      };
      records = lib.mkOption {
        type = lib.types.listOf (lib.types.submodule {
          options = {
            name = lib.mkOption {
              type = lib.types.str;
              example = "@";
              description = "Name relative to the site domain; @ is the apex";
            };
            type = lib.mkOption {
              type = lib.types.str;
              example = "MX";
              description = "Record type";
            };
            value = lib.mkOption {
              type = lib.types.str;
              example = "10 mail.example.com.";
              description = "Record data in presentation form";
            };
          };
        });
        default = [ ];
        description = ''
          Records the site declares outright rather than any host serving: mail,
          verification, DKIM and the like. dns-pooler asserts them, and deletes
          any other record that is neither derived nor ignored: at Bunny
          whoever made it, at Cloudflare only its own.
        '';
      };
      ignore = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ "_acme-challenge" "_acme-challenge.*" ];
        description = ''
          Globs of names dns-pooler never touches, for records something else
          maintains. The default leaves Caddy's ACME challenges alone; `*`
          matches dots too.
        '';
      };
      served = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.str);
        default = { };
        internal = true;
        description = ''
          The names each host's Caddy serves, relative to the site domain, set
          from every machine's configuration by the flake. dns-pooler points
          each at its host.
        '';
      };
    };
    rule-exceptions = lib.mkOption {
      type = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
      default = { };
      example = { signed-in."noticeboard: is accessible without signing in" = "anyone may read it"; };
      description = ''
        Problems that `nix flake check` reports but are intended, by rule, each
        with the reason.
      '';
    };
    well-known = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = { jmap = "https://mail.example.com/.well-known/jmap"; };
      description = ''
        Where the site domain's /.well-known/<name> redirects, by name: discovery
        that clients start from an address's own domain.
      '';
    };
    status = {
      units = lib.mkOption {
        type = lib.types.listOf (lib.types.submodule {
          options = {
            id = lib.mkOption {
              type = lib.types.str;
              description = "Stable identifier, unique on its host";
            };
            name = lib.mkOption {
              type = lib.types.str;
              description = "How the status page names it";
            };
            kind = lib.mkOption {
              type = lib.types.enum [ "service" "mesh" ];
              default = "service";
              description = ''
                A systemd service, or the mesh as the local dns-pooler sees
                its peers.
              '';
            };
            unit = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              example = "caddy.service";
              description = "The systemd unit, for a service";
            };
            command = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ ];
              description = ''
                A readiness probe that must exit zero for the running unit to
                count as healthy, such as pg_isready.
              '';
            };
          };
        });
        default = [ ];
        description = ''
          This host's infrastructure, shown beside its apps on the status
          page: what no app accounts for, but everything relies on.
        '';
      };
      fleet-units = lib.mkOption {
        type = lib.types.attrsOf (lib.types.listOf lib.types.attrs);
        default = { };
        internal = true;
        description = ''
          Every host's status units, by host, set from every machine's
          configuration by the flake.
        '';
      };
    };
    accent = {
      primary = lib.mkOption {
        type = lib.types.str;
        default = "#4F46E5";
        description = "Primary accent color in hex format";
      };
      secondary = lib.mkOption {
        type = lib.types.str;
        default = "#9333EA";
        description = "Secondary accent color in hex format";
      };
    };
    logo = {
      main = lib.mkOption {
        type = lib.types.path;
        default = ./logo.svg;
        defaultText = lib.literalMD "a plain one in the accent colours";
        description = "The site's logo, an SVG, for its home page, status page and Forgejo";
      };
      monochrome = lib.mkOption {
        type = lib.types.path;
        default = config.site.logo.main;
        defaultText = lib.literalExpression "config.site.logo.main";
        description = "The logo for where one in colour would stand out, such as the sign-in page";
      };
      favicon = lib.mkOption {
        type = lib.types.path;
        default = config.site.logo.main;
        defaultText = lib.literalExpression "config.site.logo.main";
        description = "The logo drawn to be legible at 16 pixels";
      };
    };
    assets = lib.mkPackageOption { site-assets = assets-pkg; } "site-assets" { };
    server = {
      admin = {
        hashedPassword = lib.mkOption {
          type = site-lib.str-or-secret;
          default = "";
          description = "The admin user's password, hashed";
        };
        authorizedKeys = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [];
          description = "SSH public keys for the admin user";
        };
      };
      authoritative = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Whether this server is authoritative for the domain";
      };
      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Server name";
      };
      ipv6 = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "IPv6 address for the server";
      };
      deploy-address = lib.mkOption {
        type = lib.types.str;
        default = with config.site; "${server.host}.${dns.host-domain}.${domain}";
        defaultText = lib.literalMD "the host's own DNS name";
        example = "100.101.102.103";
        description = ''
          The name or address deploy-rs reaches this host at: its address, where
          it has no DNS record yet or is only on a tailnet.
        '';
      };
    };
  };

  config = {
    site.apps = lib.mapAttrs (name: option: let
      app = config.site.apps.${name};
      domain = "${app.subdomain}.${config.site.domain}";
      client-hosts = lib.optionals (lib.isAttrs app.clients) (lib.concatLists (lib.attrValues app.clients));
    in {
      inherit domain;
      url = "https://${domain}";
      # Defined, as other modules' additions would replace a default
      clients = lib.mkIf (option.clients.default != [ ]) option.clients.default;
      # every host's Caddy proxies to each instance
      exposure = lib.mkOptionDefault (if lib.length app.hosts > 1 || lib.subtractLists app.hosts client-hosts != [ ] then "mesh" else "local");
    }) options.site.apps;
    site.ports.wireguard = site-lib.public 51820 "systemd-networkd" // { protocols = [ "udp" ]; };
    # each host's mesh key, for it alone, readable by networkd as systemd.netdev(5) asks
    site.secrets = lib.listToAttrs (map (host: lib.nameValuePair "wg-${host}" {
      kind = "key"; generate = "wireguard"; recipients = [ host ];
      group = "systemd-network"; mode = "0640";
    }) config.site.hosts) // lib.optionalAttrs (lib.isAttrs config.site.server.admin.hashedPassword) {
      admin-password-hash = { kind = "credential"; file-name = config.site.server.admin.hashedPassword.secret; description = "The admin user's password, as hashed by `mkpasswd`"; };
    };
    assertions = let
      subdomains = lib.mapAttrsToList (name: app: { inherit name; inherit (app) subdomain; })
        (lib.filterAttrs (_: app: app.enabled) config.site.apps);
      contested = lib.filterAttrs (_: claimants: lib.length claimants > 1)
        (lib.groupBy (claim: claim.subdomain) subdomains);
    in [ {
      assertion = contested == { };
      message = "site.apps: ${lib.concatStringsSep "; " (lib.mapAttrsToList (subdomain: claimants:
        "subdomain ${subdomain} claimed by ${lib.concatMapStringsSep ", " (claim: claim.name) claimants}") contested)}; "
        + "subdomains share one domain, so give one of them a distinct name in its site.nix";
    } (let
      inherit (config.site) domain;
      full = lib.filter (record: record.name == domain || lib.hasSuffix ".${domain}" record.name) config.site.dns.records;
    in {
      assertion = full == [ ];
      message = "site.dns.records: ${lib.concatMapStringsSep ", " (record: record.name) full} should be relative to ${domain}, "
        + "such as www for www.${domain}, and @ for the domain itself";
    }) ];
  };
}
