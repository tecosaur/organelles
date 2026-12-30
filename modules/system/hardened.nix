{ config, lib, pkgs, ... }:

# A bunch of this is lifted from
# <https://mdleom.com/blog/2020/03/04/caddy-nixos-part-2>

{
  services.openssh.settings = {
    PasswordAuthentication = false;
    KbdInteractiveAuthentication = false;
  };

  users.mutableUsers = false;

  # resolved passes everything but names a link claims on to Unbound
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
        forward-addr = [
          "2606:4700:4700::1112@853#cloudflare-dns.com"
          "2606:4700:4700::1002@853#cloudflare-dns.com"
          "1.1.1.2@853#cloudflare-dns.com"
          "1.0.0.2@853#cloudflare-dns.com"
          "2620:fe::fe@853#dns.quad9.net"
          "2620:fe::9@853#dns.quad9.net"
          "9.9.9.9@853#dns.quad9.net"
          "149.112.112.112@853#dns.quad9.net"
        ];
      } ];
    };
  };
  services.resolved = {
    enable = true;
    settings.Resolve = {
      # Otherwise servers from DHCP are used too
      Domains = [ "~." ];
      FallbackDNS = [ ];
    };
  };
  systemd.services.unbound.serviceConfig.RestartSec = lib.mkForce "1s";
  site.status.units = [ { id = "unbound"; name = "Unbound"; unit = "unbound.service"; } ];
  # time.cloudflare.com by address, as a wrong clock stops DNS over TLS
  services.timesyncd.servers = config.networking.timeServers ++ [ "162.159.200.1" ];

  networking.nftables.enable = true;

  # Network stack hardening + perf
  boot.kernelModules = [ "tcp_bbr" ];
  boot.kernel.sysctl = {
    # Disable magic SysRq key
    "kernel.sysrq" = 0;
    # Ignore ICMP broadcasts to avoid participating in Smurf attacks
    "net.ipv4.icmp_echo_ignore_broadcasts" = 1;
    # Ignore bad ICMP errors
    "net.ipv4.icmp_ignore_bogus_error_responses" = 1;
    # Reverse-path filter for spoof protection
    "net.ipv4.conf.default.rp_filter" = 1;
    "net.ipv4.conf.all.rp_filter" = 1;
    # SYN flood protection
    "net.ipv4.tcp_syncookies" = 1;
    # Do not accept ICMP redirects (prevent MITM attacks)
    "net.ipv4.conf.all.accept_redirects" = 0;
    "net.ipv4.conf.default.accept_redirects" = 0;
    "net.ipv4.conf.all.secure_redirects" = 0;
    "net.ipv4.conf.default.secure_redirects" = 0;
    "net.ipv6.conf.all.accept_redirects" = 0;
    "net.ipv6.conf.default.accept_redirects" = 0;
    # Do not send ICMP redirects (we are not a router)
    "net.ipv4.conf.all.send_redirects" = 0;
    # Do not accept IP source route packets (we are not a router)
    "net.ipv4.conf.all.accept_source_route" = 0;
    "net.ipv6.conf.all.accept_source_route" = 0;
    # Protect against tcp time-wait assassination hazards
    "net.ipv4.tcp_rfc1337" = 1;
    "net.ipv4.tcp_fastopen" = 3;
    ## Bufferbloat mitigations
    "net.ipv4.tcp_congestion_control" = "bbr";
    "net.core.default_qdisc" = "cake";
  };
}
