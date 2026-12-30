{ config, lib, pkgs, ... }:

let
  tags = [ "tag:sys-relay" ];
  inherit (config.site.apps) headscale;
  inherit (config.site.secrets) tailscale-preauth;
in {
  imports = [ ./nodes.nix ./serve.nix ];

  site.status.units = [ { id = "tailscale"; name = "Tailscale"; unit = "tailscaled.service"; } ];

  services.tailscale = {
    enable = true;
    port = config.site.ports.tailscale.port;
    openFirewall = false;
    useRoutingFeatures = "server";
    # key generated with: `headscale preauthkeys create -u 1 -e 99y --reusable --tags tag:sys-relay`
    authKeyFile = lib.mkIf (headscale.enabled && builtins.pathExists tailscale-preauth.file) tailscale-preauth.credential;
    extraUpFlags = [
      "--reset"
      "--accept-dns=false" # No need for MagicDNS
      "--advertise-exit-node"
      # "--ssh"
    ] ++ lib.optionals headscale.enabled [
      "--login-server=${headscale.url}"
      "--advertise-tags=${lib.concatStringsSep "," tags}"
    ];
    extraSetFlags = [ "--relay-server-port=${toString headscale.ports.relay.port}" ];
  };

  services.networkd-dispatcher = {
    enable = true;
    rules."50-tailscale" = {
      onState = ["routable"];
      script = let
        uplink = config.systemd.network.networks."10-uplink".matchConfig.Name;
      in ''[ "$IFACE" != ${uplink} ] || ${lib.getExe pkgs.ethtool} -K ${uplink} rx-udp-gro-forwarding on rx-gro-list off'';
    };
  };
}
