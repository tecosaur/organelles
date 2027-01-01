{ config, lib, pkgs, site-lib, ... }:

# resolved passes everything but the local domains on to Unbound

let
  inherit (config.site.server) host resolver;
  uplink = config.systemd.network.networks."10-uplink".matchConfig.Name;
  private-networks = [ "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16" "fc00::/7" "fe80::/10" ];
in lib.mkIf resolver.enable (lib.mkMerge [ {
  services.unbound = {
    enable = true;
    # Fetches it unencrypted at each start
    enableRootTrustAnchor = false;
    settings = {
      server = {
        trust-anchor-file = lib.mkDefault "${pkgs.dns-root-data}/root.key";
        prefetch = true;
        serve-expired = true;
        # How long a name looked up before it exists stays unresolvable
        cache-max-negative-ttl = 5;
      };
      forward-zone = [ {
        name = ".";
        forward-tls-upstream = true;
        forward-addr = resolver.forwards;
      } ];
    };
  };
  systemd.services.unbound.serviceConfig.RestartSec = lib.mkForce "1s";
  site.status.units = [ { id = "unbound"; name = "Unbound"; unit = "unbound.service"; } ];

  services.resolved.settings.Resolve = {
    # Otherwise servers from DHCP are used too
    Domains = [ "~." ];
    FallbackDNS = [ ];
  };
  systemd.network.networks."10-uplink".domains = lib.mkIf (resolver.local-domains != [ ]) (map (domain: "~${domain}") resolver.local-domains);

  # time.cloudflare.com by address, as a wrong clock stops DNS over TLS
  services.timesyncd.servers = config.networking.timeServers ++ [ "162.159.200.1" ];
} (lib.mkIf resolver.serve-lan {
  site.ports.resolver = site-lib.public 53 "unbound" // { protocols = [ "tcp" "udp" ]; hosts = [ host ]; };
  services.unbound.settings.server = {
    # Not every address, as resolved has port 53 on one
    interface = [ "127.0.0.1" "::1" uplink ];
    access-control = map (network: "${network} allow") ([ "127.0.0.0/8" "::1/128" ] ++ private-networks);
    local-zone = map (domain: ''"${domain}." always_refuse'') resolver.local-domains;
  };
  systemd.services.unbound = {
    # Unbound exits while the uplink has no address
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    startLimitIntervalSec = 0;
  };
}) ])
