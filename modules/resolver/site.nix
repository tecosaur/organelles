{ lib, ... }:

{
  options.site.server.resolver = {
    enable = lib.mkEnableOption "looking names up with Unbound, always encrypted; without it, this host uses its network's own DNS servers" // { default = true; };
    forwards = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "[0-9a-fA-F.:]+@[0-9]+#.+");
      default = [
        "2606:4700:4700::1112@853#cloudflare-dns.com"
        "2606:4700:4700::1002@853#cloudflare-dns.com"
        "1.1.1.2@853#cloudflare-dns.com"
        "1.0.0.2@853#cloudflare-dns.com"
        "2620:fe::fe@853#dns.quad9.net"
        "2620:fe::9@853#dns.quad9.net"
        "9.9.9.9@853#dns.quad9.net"
        "149.112.112.112@853#dns.quad9.net"
      ];
      description = ''
        The DNS servers to ask, over TLS: each an address and port, then the
        name its certificate must have. The default ones block malware.
      '';
    };
    local-domains = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "lan" ];
      description = ''
        Domains only this host's own network knows, looked up with the DNS
        servers it gives out, usually unencrypted.
      '';
    };
  };
}
