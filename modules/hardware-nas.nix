{ config, pkgs, modulesPath, site-lib, ... }:

{
  nixpkgs.hostPlatform = "x86_64-linux";

  system.stateVersion = "26.05";
  # Postgres state is per major version; move it with upgrade-pg-cluster
  services.postgresql.package = pkgs.postgresql_18;

  boot = {
    initrd = {
      availableKernelModules = [ "xhci_pci" "thunderbolt" "ahci" "nvme" "usb_storage" "sd_mod" "tpm_crb" "tpm_tis" "igc" ];
      kernelModules = [ "kvm-amd" ];
      clevis = { # Requires the kernel modules: tpm_crb, tpm_tis, and igc (Intel NIC)
        enable = true;
        useTang = true;
        devices."${config.fileSystems."/data".device}".secretFile =
          site-lib.secrets-dir + "/keys/clevis-${config.site.server.host}.jwe";
      };
      network.enable = true;
      systemd.network.wait-online.extraArgs = [ "-4" "--interface=enp101s0:routable" ];
    };
    kernelPackages = pkgs.linuxPackages_latest;
    kernel.sysctl = {
      "vm.swappiness" = 40;
      "net.core.rmem_max" = 8388608;
      "net.core.wmem_max" = 8388608;
    };
    extraModulePackages = [ ];
    loader.systemd-boot.enable = true;
    loader.efi.canTouchEfiVariables = true;
  };

  hardware.cpu.amd.updateMicrocode = true;
  hardware.enableRedistributableFirmware = true;

  fileSystems."/" =
    {
      device = "/dev/disk/by-partlabel/nixos";
      fsType = "bcachefs";
      options = [ "x-systemd.mount-timeout=0" ];
      # options = [ "X-mount.subdir=root" ];
    };

  # fileSystems."/nix" =
  #   {
  #     device = "/dev/disk/by-partlabel/nixos";
  #     fsType = "bcachefs";
  #     options = [ "X-mount.subdir=nix" ];
  #   };

  # fileSystems."/var/log" =
  #   {
  #     device = "/dev/disk/by-partlabel/nixos";
  #     fsType = "bcachefs";
  #     options = [ "X-mount.subdir=log" ];
  #   };

  fileSystems."/boot" = {
    device = "/dev/disk/by-partlabel/ESP";
    fsType = "vfat";
    options = [
      "fmask=0022"
      "dmask=0022"
    ];
  };

  fileSystems."/data" = {
    device = "/dev/disk/by-label/Data";
    fsType = "bcachefs";
    neededForBoot = true; # See <https://github.com/NixOS/nixpkgs/issues/357755>
    # A missing member whose data is still replicated must not stall boot.
    options = [ "x-systemd.mount-timeout=0" "x-systemd.wants=network-online.target" "degraded=yes" ];
  };

  # Swap churn wore out the first boot drive; zram takes it, the partition is overflow.
  zramSwap.enable = true;
  swapDevices = [{
    device = "/dev/disk/by-partlabel/swap";
  }];

  networking = {
    enableIPv6 = true;
    tempAddresses = "disabled";
    usePredictableInterfaceNames = true;
    useNetworkd = true;
    useDHCP = true;
    dhcpcd.enable = false;
  };

  site.ports.mdns.hosts = [ config.site.server.host ];

  systemd.network = {
    enable = true;
    wait-online.ignoredInterfaces =
      [ "lo" ] ++ (if config.services.tailscale.enable then [ "tailscale0" ] else []);
    networks."10-uplink" = {
      matchConfig.Name = "enp101s0";
      # The router answers for names on the home network, without TLS
      domains = [ "~lan" ];
      routes = [ { Gateway = "_ipv6ra"; } ];
      networkConfig = {
        DHCP = "yes";
        IPv6AcceptRA = true;
        IPv6PrivacyExtensions = "no";
        MulticastDNS = true;
      };
      linkConfig.Multicast = true;
      ipv6AcceptRAConfig = {
        Token = "eui64";
        UseDNS = true;
      };
    };
  };

  site.apps.beszel.extra-filesystems = [ "/data__Data Volume" ];
}
