# Rules only for the sites here
{ lib }:

config:

let
  this-host = config.site.server.host;
  services = lib.filterAttrs (_: service: service.enable) config.systemd.services;
  apps = lib.filterAttrs (_: app: app.enabled && lib.elem this-host app.hosts) config.site.apps;
in import ../site/rules.nix { inherit lib; } config // {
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

  # Updates may disable a feature with only a warning
  warnings = config.warnings;
}
