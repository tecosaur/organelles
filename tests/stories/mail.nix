# Receiving, filing, reading and sending mail, for users and apps
{ sites, lib, pkgs, ... }:

let
  plain = sites.shapes.lone-bunny-hosted;
  with-mail = mail: sites.site {
    # site-root provides JMAP autodiscovery
    hosts = by-name: plain.conf.hosts by-name // { common = [ by-name.hardware-vm by-name.site-root ]; };
    site = lib.recursiveUpdate plain.conf.site { inherit mail; };
  };
  addressed.domains = {
    "example.org" = { users = [ "ada" "ben" ]; filing = "{location}@{user}.{domain}"; catch-subdomains = "ada"; };
    "friends.example.org".group = "friends";
  };
  client = pkgs.writers.writePython3 "mail-client" {
    libraries = packages: with packages; [ dkimpy dnspython pyspf ];
    doCheck = false;
  } ./mail/client.py;
in {
  sites = {
    inherit plain;
    addressed = with-mail addressed;
    relayed = with-mail (addressed // { relay = { host = "smtp.example.net"; username.secret = "mail-relay-username"; spf = "include:example.net"; }; });
  };
  script = ''
    mail_client = "${client}"
    ${builtins.readFile ./mail/story.py}
  '';
}
