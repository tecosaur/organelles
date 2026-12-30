{ config, lib, ... }:

let
  app = config.site.apps.mail;
  inherit (config.site) domain;
  inherit (config.site.mail) oidc;
  hostname = app.domain;
  stalwart = config.site.upstream app;
  # Stalwart's HTTP routes in 1.3.1. Under /api, Bulwark has its own
  # /api/account/* and /api/auth/*, so of those only Stalwart's exact paths.
  stalwart-paths = [
    "/jmap" "/jmap/*" "/dav" "/dav/*" "/.well-known/*" "/robots.txt"
    "/admin*" "/account*"
    "/api/account" "/api/auth" "/api/auth/client"
    "/api/calendar/*" "/api/discover/*" "/api/live/*" "/api/schema" "/api/schema/*" "/api/token/*"
    # Its pages for visitors, with their assets, theme and API. Bulwark's own booking and
    # poll links are to /book and /poll too, and so don't work
    "/book" "/book/*" "/poll" "/poll/*" "/rsvp" "/rsvp/*" "/video/*" "/calendar/rsvp"
    "/ui-*" "/branding"
    "/api/booking/*" "/api/poll/*" "/api/pow" "/api/rsvp" "/api/signin/*"
  ];
  # Its own OAuth can't sign these users in; its oauth-protected-resource sends clients
  # to Authelia instead
  withheld-paths = [ "/.well-known/oauth-authorization-server*" "/.well-known/openid-configuration*" ];
  # Client autoconfiguration; Caddy matches paths case-insensitively, as Outlook needs
  autoconfig-paths = [
    "/.well-known/autoconfig/*" "/.well-known/mail-v1.xml" "/.well-known/user-agent-configuration.json"
    "/mail/config-v1.1.xml" "/autodiscover/*"
  ];
  to-stalwart = paths: ''
    @stalwart path ${toString paths}
    handle @stalwart {
        # Bulwark's own calls go unforwarded: Stalwart refuses a forwarded loopback address
        @loopback remote_ip 127.0.0.0/8 ::1
        reverse_proxy @loopback ${stalwart.to} {
            ${stalwart.balancing}
            flush_interval -1
            header_up -X-Forwarded-For
        }
        ${config.site.proxy app}
    }
  '';
in {
  config = lib.mkIf config.site.databases.may-serve {
    services.bulwark = {
      enable = true;
      # Not 127.0.0.1: Next.js rewrites that to localhost, then takes it for another origin and
      # proxies to itself over https
      hostname = "localhost";
      port = app.ports.bulwark.port;
      updateCheck.enabled = false;
      telemetry.enabled = false;
      settings = {
        jmapServerUrl = "https://${hostname}";
        oauth = {
          enabled = true;
          # Stalwart knows only Authelia's tokens and app passwords
          only = true;
          clientId = oidc.bulwark-client;
          clientSecretFile = app.auth.clients.${oidc.bulwark-client}.secret.credential;
          issuerUrl = oidc.issuer;
          scopes = "openid profile ${oidc.account-claim} offline_access";
        };
        # Shared by both hosts, so a sign-in survives a switch between them
        sessionSecretFile = app.secrets.bulwark-session.credential;
        # Its /admin is Stalwart's here
        stalwartAdminAccess = "off";
      };
    };
    # Bulwark's server-side JMAP calls then go through this host's Caddy
    networking.hosts = {
      "127.0.0.1" = [ hostname ];
      "::1" = [ hostname ];
    };
    services.caddy.virtualHosts = {
      ${hostname}.extraConfig = ''
        @withheld path ${toString withheld-paths}
        handle @withheld {
            respond 404
        }
        ${to-stalwart (stalwart-paths ++ autoconfig-paths)}
        handle {
            reverse_proxy localhost:${toString app.ports.bulwark.port}
        }
      '';
      "mta-sts.${domain}".extraConfig = ''
        ${to-stalwart [ "/.well-known/mta-sts.txt" ]}
        handle {
            respond 404
        }
      '';
    } // lib.genAttrs [ "autoconfig.${domain}" "autodiscover.${domain}" ] (_: {
      extraConfig = ''
        ${to-stalwart autoconfig-paths}
        handle {
            respond 404
        }
      '';
    });
  };
}
