{ config, lib, pkgs, ... }:

# Each shared app is a machine of its own in the tailnet: a second tailscaled, in userspace, which
# passes connections to a Caddy listener that serves only that app. The host's tailscaled can only get
# certificates for its own names, so each machine gets its own, and Caddy reads them from files.

let
  inherit (config.site) apps dns tailnet;
  inherit (tailnet) nodes redirect-port;
  tailscale = config.services.tailscale.package;
  caddy = config.services.caddy;
  not-run = lib.filter (name: !apps.${name}.enabled) tailnet.shared-apps;
  unit = name: "tailnet-node-${name}";
  socket = name: "/run/${unit name}/tailscaled.sock";
  cert-dir = name: "/var/lib/tailnet-certs/${name}";
  # Holds the key too, so that Caddy never reads one without the other
  cert = name: "${cert-dir name}/key-and-cert.pem";
  each = f: lib.mkMerge (lib.mapAttrsToList f nodes);
  each-line = f: lib.concatStrings (lib.mapAttrsToList f nodes);
  publish = name: node: pkgs.writeShellApplication {
    name = "${unit name}-publish";
    runtimeInputs = [ tailscale pkgs.jq pkgs.coreutils pkgs.diffutils ];
    text = ''
      ts() { tailscale --socket=${socket name} "$@"; }
      state() { ts status --json 2>/dev/null | jq -r "$1" || true; }

      if [ "$(state .BackendState)" != Running ]; then
        echo "Waiting for this machine to join the tailnet; run: sudo tailnet-login"
        until [ "$(state .BackendState)" = Running ]; do sleep 10; done
      fi
      ts serve reset
      ts serve --bg --tcp=80 tcp://127.0.0.1:${toString redirect-port}
      ts serve --bg --tcp=443 --proxy-protocol=2 tcp://127.0.0.1:${toString node.port}

      # Tailscale renews a certificate that is asked for close to its end
      while true; do
        have=$(state '.Self.DNSName | rtrimstr(".")')
        if [ "$have" != ${node.domain} ]; then
          echo "<4>The tailnet calls this machine $have, not ${node.domain}: delete the Service or machine with that name, then rename this one"
          sleep 60
        elif ts cert --min-validity=720h --cert-file=cert.new --key-file=key.new ${node.domain}; then
          cat key.new cert.new > both.new
          rm key.new cert.new
          chmod 640 both.new
          if cmp -s both.new key-and-cert.pem; then rm both.new; else mv both.new key-and-cert.pem; fi
          sleep 1d
        else
          sleep 5m
        fi
      done
    '';
  };
  login = pkgs.writeShellApplication {
    name = "tailnet-login";
    runtimeInputs = [ tailscale pkgs.jq ];
    text = ''
      [ "$(id -u)" = 0 ] || { echo "Run this with sudo" >&2; exit 1; }
    '' + each-line (name: _: ''
      if [ "$(tailscale --socket=${socket name} status --json | jq -r .BackendState)" = Running ]; then
        echo "${name}: already in the tailnet"
      else
        echo "${name}: open the link below and sign in"
        tailscale --socket=${socket name} up --hostname=${name} --accept-dns=false
      fi
    '');
  };
in {
  config = lib.mkIf (nodes != { }) {
    assertions = [
      { assertion = dns.provider == "tailscale";
        message = "site.tailnet.shared-apps is set, but site.dns.provider is ${dns.provider}; only a site whose domain is a tailnet's can share apps this way";
      }
      { assertion = not-run == [ ];
        message = "site.tailnet.shared-apps names ${toString not-run}, which no host runs";
      }
    ];

    environment.systemPackages = [ login ];

    users.users = lib.mapAttrs' (_: node: lib.nameValuePair node.user {
      isSystemUser = true;
      group = node.user;
    }) nodes;
    users.groups = lib.mapAttrs' (_: node: lib.nameValuePair node.user { }) nodes;

    # Caddy only loads if every certificate exists, so each has a self-signed one until its machine joins.
    # An activation script, as a switch reloads Caddy before it starts new units.
    system.activationScripts.tailnet-certs = {
      deps = [ "users" "groups" ];
      text = each-line (name: node: ''
        install -d -m 0750 -o ${node.user} -g ${caddy.group} ${cert-dir name}
        if [ ! -s ${cert name} ]; then
          ${lib.getExe pkgs.openssl} req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 3650 \
            -subj "/CN=${node.domain}" -addext "subjectAltName=DNS:${node.domain}" \
            -keyout - 2>/dev/null > ${cert name}
          chown ${node.user}:${caddy.group} ${cert name}
          chmod 640 ${cert name}
        fi
      '');
    };

    systemd.services = lib.mkMerge [
      (each (name: node: {
        ${unit name} = {
          description = "The tailnet machine ${name}";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          # Without the firewall it could reach every local port
          requires = [ "nftables.service" ];
          after = [ "network-online.target" "nftables.service" ];
          sandboxed = true;
          serviceConfig = {
            Type = "notify";
            ExecStart = "${tailscale}/bin/tailscaled --tun=userspace-networking --port=0 "
              + "--statedir=/var/lib/tailnet-nodes/${name} --socket=${socket name}";
            User = node.user;
            Group = node.user;
            StateDirectory = "tailnet-nodes/${name}";
            StateDirectoryMode = "0700";
            RuntimeDirectory = unit name;
            RuntimeDirectoryMode = "0700";
            RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" "AF_NETLINK" ];
            Restart = "on-failure";
            RestartSec = 5;
          };
        };
        "${unit name}-publish" = {
          description = "Serve and certify the tailnet machine ${name}";
          wantedBy = [ "multi-user.target" ];
          bindsTo = [ "${unit name}.service" ];
          after = [ "${unit name}.service" ];
          sandboxed = true;
          serviceConfig = {
            ExecStart = lib.getExe (publish name node);
            User = node.user;
            Group = caddy.group;
            StateDirectory = "tailnet-certs/${name}";
            StateDirectoryMode = "0750";
            WorkingDirectory = cert-dir name;
            Restart = "on-failure";
            RestartSec = 30;
          };
        };
      }))
      {
        tailnet-certs-reload = {
          description = "Load the tailnet machines' new certificates into Caddy";
          serviceConfig = {
            Type = "oneshot";
            # The machines renew together, and a change during the reload is missed
            ExecStartPre = "${pkgs.coreutils}/bin/sleep 3";
            ExecStart = "${config.systemd.package}/bin/systemctl try-reload-or-restart caddy.service";
          };
        };
      }
    ];
    systemd.paths.tailnet-certs-reload = {
      wantedBy = [ "multi-user.target" ];
      pathConfig.PathChanged = map cert (lib.attrNames nodes);
    };

    # In userspace, tailscaled passes a connection to any port it does not serve on to the same port of
    # this host, where every app listens. So each may only reach its own app, and the resolver.
    networking.nftables = {
      tables.tailnet-nodes = {
        family = "inet";
        content = ''
          chain output {
            type filter hook output priority filter - 1; policy accept;
            ${each-line (_: node: ''
              ct state new meta skuid "${node.user}" fib daddr type local tcp dport != { 53, ${toString redirect-port}, ${toString node.port} } reject with tcp reset
              ct state new meta skuid "${node.user}" oifname "lo" ip daddr 127.0.0.0/8 udp dport != 53 reject
              ct state new meta skuid "${node.user}" oifname "lo" ip6 daddr ::1 udp dport != 53 reject
            '')}
          }
        '';
      };
      # These users do not exist where the rules are checked
      preCheckRuleset = ''
        sed -i 's/skuid "ts-[^"]*"/skuid "root"/' ruleset.conf
      '';
    };

    services.caddy = {
      # tailscaled gives each visitor's address in the PROXY protocol. HTTP/3 is off, as only TCP is passed on
      globalConfig = each-line (_: node: ''
        servers 127.0.0.1:${toString node.port} {
          protocols h1 h2
          listener_wrappers {
            proxy_protocol {
              allow 127.0.0.1/32
            }
            tls
          }
        }
      '');
      virtualHosts = each (name: node: let usual = caddy.virtualHosts.${node.domain}; in {
        # Apps on this host connect here, as its hosts file has the name
        ${node.domain}.extraConfig = lib.mkBefore "tls ${cert name} ${cert name}\n";
        "http://${node.domain}:${toString redirect-port}" = {
          listenAddresses = [ "127.0.0.1" ];
          inherit (usual) logFormat;
          extraConfig = "redir https://${node.domain}{uri} permanent";
        };
        "https://${node.domain}:${toString node.port}" = {
          listenAddresses = [ "127.0.0.1" ];
          inherit (usual) logFormat extraConfig;
        };
      });
    };
  };
}
