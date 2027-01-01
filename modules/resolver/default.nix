{ config, lib, pkgs, ... }:

# resolved passes everything but the local domains on to Unbound

let
  inherit (config.site.server) resolver;
in lib.mkIf resolver.enable {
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
}
