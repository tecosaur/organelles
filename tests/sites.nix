# The sites under test, created with mkSite like any user's site
{ lib, mkSite, secrets ? ./secrets }:

let
  this-mkSite = mkSite;
  # Copied to its own store path, so that unrelated changes to the repository do not affect it
  unchanging = path: builtins.path { inherit path; name = "source"; };
  # No revision, so that a commit only affects tests whose inputs it changes
  make-site = { modified ? 1, modules ? [ ], secrets-dir ? secrets, mkSite ? this-mkSite }: conf: let
    outputs = mkSite {
      self = outputs // { outPath = unchanging secrets-dir; lastModified = modified; _type = "flake"; inputs = { }; };
      secrets = unchanging secrets-dir;
      modules = [ ./modules ] ++ modules;
      inherit conf;
    };
  in outputs // { inherit conf; };
  apps = lib.attrNames (builtins.readDir ../apps);
in rec {
  inherit apps;
  site = make-site { };
  own = make-site { secrets-dir = ../secrets; } ../conf;
  made-by = mkSite: make-site { inherit mkSite; };
  site-at = modified: make-site { inherit modified; };
  tinkered = make-site { modules = [ ./tinkered ]; } (lone (by-name: with by-name; [
    authelia lldap memos noticeboard sftpgo speedtest { services.journald.settings.Journal.SystemMaxUse = lib.mkForce "200M"; }
  ]) { }).conf;
  # A site with one host, alpha, using Cloudflare for DNS
  lone = modules: settings: site {
    hosts = by-name: {
      common = [ ];
      hosts.alpha = { server.authoritative = true; modules = [ by-name.hardware-vm ] ++ modules by-name; };
    };
    site = { domain = "example.org"; dns.provider = "cloudflare"; } // settings;
  };

  alone = lib.genAttrs apps (app: lone (by-name: map (name: by-name.${name}) ([ app ] ++ beside.${app} or [ ])) (needed.${app} or { }));
  beside = { mail = [ "authelia" "lldap" ]; syncthing = [ "lldap" ]; };
  everything = all-but [ ];
  all-but = left-out: lone (by-name: map (name: by-name.${name}) (lib.subtractLists left-out (apps ++ optional-modules))) (lib.foldl' lib.recursiveUpdate { } (lib.attrValues needed));
  optional-modules = [ "authelia" "beszel-agent" "beszel-hub" "crowdsec" "headscale" "lldap" "site-root" "zsh" ];
  needed = {
    mail = { inherit (hosted) mail; };
    scrobbler.apps.multi-scrobbler = { jellyfin-user = "ada"; listenbrainz-user = "ada"; };
  };

  hosted.mail = {
    domains."example.org" = { users = [ "ada" ]; catch-all = "ada"; };
    admins = [ "ada" ];
    storage.primary.alpha = 1000000000;
  };
  relayed.mail.relay = { host = "smtp.example.net"; username.secret = "mail-relay-username"; spf = "include:example.net"; from = "alpha@example.net"; };

  # comparisons.nix checks that every pair of options appears in one of these
  shapes = let
    sign-in = [ "authelia" "lldap" ];
    site-of = { hosts, settings, common ? [ ] }: site {
      hosts = by-name: let modules = map (name: by-name.${name}); in {
        common = [ by-name.hardware-vm ] ++ modules common;
        hosts = lib.mapAttrs (name: names: { modules = modules names; server.authoritative = name == "alpha"; }) hosts;
      };
      site = { domain = "example.org"; } // settings;
    };
    ha = { ha.preference = [ "alpha" "beta" ]; };
    one = { databases.host = "alpha"; };
    dns = provider: { dns = { inherit provider; }; };
  in {
    lone-bunny-hosted = site-of {
      hosts.alpha = sign-in ++ [ "mail" "storyteller" ];
      settings = dns "bunny" // hosted;
    };
    lone-cloudflare-relayed = site-of {
      hosts.alpha = sign-in ++ [ "storyteller" "site-root" ];
      settings = dns "cloudflare" // relayed;
    };
    lone-tailnet = site-of {
      hosts.alpha = sign-in ++ [ "sftpgo" ];
      settings = dns "tailscale" // { domain = "tail1234.ts.net"; tailnet.shared-apps = [ "sftpgo" ]; };
    };
    lone-tailnet-relayed = site-of {
      hosts.alpha = sign-in ++ [ "memos" ];
      settings = dns "tailscale" // relayed // { domain = "tail1234.ts.net"; };
    };
    two-cloudflare = site-of {
      hosts = { alpha = sign-in; beta = [ "storyteller" "sftpgo" "vaultwarden" ]; };
      settings = dns "cloudflare" // one;
    };
    two-cloudflare-hosted = site-of {
      hosts = { alpha = sign-in ++ [ "storyteller" ]; beta = [ ]; };
      common = [ "mail" ];
      settings = dns "cloudflare" // one // hosted;
    };
    two-replicated-relayed = site-of {
      hosts = { alpha = sign-in; beta = sign-in ++ [ "storyteller" ]; };
      settings = dns "bunny" // ha // relayed;
    };
    three-replicated-hosted = site-of {
      hosts = { alpha = sign-in ++ [ "forgejo" ]; beta = sign-in ++ [ "storyteller" ]; gamma = [ ]; };
      common = [ "mail" "vaultwarden" ];
      settings = dns "bunny" // ha // hosted;
    };
    three-replicated-apart = site-of {
      hosts = { alpha = sign-in; beta = sign-in; gamma = [ "storyteller" "memos" ]; };
      settings = dns "bunny" // ha;
    };
    three-replicated = site-of {
      hosts = { alpha = sign-in; beta = sign-in ++ [ "storyteller" ]; gamma = [ ]; };
      settings = dns "bunny" // ha;
    };
    three-cloudflare-relayed = site-of {
      hosts = { alpha = sign-in; beta = [ "memos" ]; gamma = [ "storyteller" ]; };
      settings = dns "cloudflare" // one // relayed;
    };
  };
}
