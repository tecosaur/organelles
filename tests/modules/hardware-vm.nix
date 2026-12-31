# A NixOS test driver virtual machine, using tests/outside as its internet connection
{ config, lib, modulesPath, ... }:

let
  # Fixed, so that addresses do not change when hosts are added
  number = toString { alpha = 1; beta = 2; gamma = 3; }.${config.site.server.host};
in {
  imports = [ "${modulesPath}/virtualisation/qemu-vm.nix" "${modulesPath}/testing/test-instrumentation.nix" ];
  networking.useDHCP = false;
  systemd.network.enable = true;
  # Public addresses, as dns-pooler does not publish private ones
  systemd.network.networks."10-uplink" = {
    matchConfig.Name = "eth1";
    address = [ "11.0.0.${number}/24" "2a11::${number}/64" ];
    gateway = [ "11.0.0.10" "2a11::10" ];
    dns = [ "11.0.0.10" ];
    domains = [ "~lan" ];
  };
  # The root key outside.py signs with, also for the last release's Stubby
  services.stubby.settings.dnssec_trust_anchors = "${../outside/dns-root.key}";
  services.unbound.settings.server.trust-anchor-file = "${../outside/dns-root.key}";
  security.pki.certificateFiles = [ ../outside/ca.crt ];
  virtualisation = { memorySize = lib.mkDefault 4096; cores = 4; diskSize = 8192; };
  system.stateVersion = lib.trivial.release;
}
