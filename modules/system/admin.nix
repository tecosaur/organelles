{ config, lib, ... }:

let
  inherit (config.site.server) admin;
in {
  services.openssh = {
    enable = true;
    ports = [ config.site.ports.ssh.port ];
    openFirewall = false;
  };

  users.users.admin = {
    name = "admin";
    hashedPassword = lib.mkIf (lib.isString admin.hashedPassword) admin.hashedPassword;
    hashedPasswordFile = lib.mkIf (lib.isAttrs admin.hashedPassword) config.site.secrets.admin-password-hash.decrypted;
    isNormalUser = true;
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = admin.authorizedKeys;
  };
  security.sudo.wheelNeedsPassword = false;
  nix.settings.trusted-users = [ "@wheel" ]; # https://github.com/serokell/deploy-rs/issues/25
}
