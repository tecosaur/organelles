{ config, pkgs, inputs, ... }:

{
  time.timeZone = "UTC";

  services.resolved.enable = true;

  services.journald.settings.Journal = {
    SystemMaxUse = "1G";
    SystemMaxFileSize = "100M";
    MaxFileSec = "1day";
    MaxRetentionSec = "2months";
  };
  systemd.coredump.settings.Coredump.MaxUse = "256M";

  boot.loader.systemd-boot.configurationLimit = 5;

  # For apps that run a Redis server of their own
  services.redis.package = pkgs.valkey;

  nix = {
    # Currently needed for flake support, might not be needed in the future
    package = pkgs.nixVersions.latest;

    extraOptions = ''
      experimental-features = nix-command flakes
      min-free = ${toString (500 * 1024 * 1024)}
    '';

    gc = {
      automatic = true;
      dates = "weekly";
      options = "--delete-older-than 30d";
    };

    settings.auto-optimise-store = true;

    # From flake-utils-plus: NIX_PATH and the registry follow this flake's inputs
    generateNixPathFromInputs = true;
    linkInputs = true;
    generateRegistryFromInputs = true;
  };

  # Shown by `nix-info -m`
  system.configurationRevision = inputs.self.rev or null;
}
