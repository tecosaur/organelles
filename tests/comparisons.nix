# Checks that compare several sites
{ lib, pkgs, sites }:

let
  config-of = site: site.nixosConfigurations.alpha.config;
  choices-of = shape: let
    settings = shape.conf.site;
    inherit (shape.conf.hosts (lib.genAttrs (sites.apps ++ sites.optional-modules ++ [ "hardware-vm" ]) lib.id)) common hosts;
    runs = map (host: common ++ host.modules) (lib.attrValues hosts);
    apps-on = host: lib.subtractLists ([ "hardware-vm" "mail" ] ++ sites.optional-modules) host != [ ];
  in [
    "${toString (lib.length runs)} hosts"
    (if settings ? ha then "replicated" else "unreplicated")
    settings.dns.provider
    (if settings.mail.domains or { } != { } then "mail hosted" else if settings ? mail then "mail relayed" else "no mail")
    (if lib.all (host: apps-on host -> lib.elem "authelia" host) runs then "sign-in beside the apps" else "sign-in apart")
  ];
  pairs-of = choices: lib.concatLists (lib.imap0 (at: choice: map (other: "${choice}, ${other}") (lib.drop (at + 1) choices)) choices);
  every-choice = [
    [ "1 hosts" "2 hosts" "3 hosts" ]
    [ "unreplicated" "replicated" ]
    [ "bunny" "cloudflare" "tailscale" ]
    [ "no mail" "mail relayed" "mail hosted" ]
    [ "sign-in beside the apps" "sign-in apart" ]
  ];
  every-pair = lib.unique (lib.concatMap pairs-of (lib.foldr (choices: rest: lib.concatMap (choice: map (tail: [ choice ] ++ tail) rest) choices) [ [ ] ] every-choice));
  impossible = [ "1 hosts, replicated" "1 hosts, sign-in apart" "2 hosts, tailscale" "3 hosts, tailscale" "replicated, tailscale" "replicated, cloudflare" "tailscale, mail hosted" "tailscale, sign-in apart" ];
  # units are not restarted when only this changes
  units-of = config: lib.mapAttrs (_: unit: lib.filter (line: !lib.hasPrefix "X-Reload-Triggers=" line) (lib.splitString "\n" unit.text)) config.systemd.units;
in lib.mapAttrs (name: problems: if problems == [ ] then pkgs.writeText name "" else throw (lib.concatLines problems)) {
  # Most faults come from a combination of two options
  pairs-of-choices = map (pair: "no site in tests/sites.nix covers: ${pair}")
    (lib.subtractLists (impossible ++ lib.concatMap (shape: pairs-of (choices-of shape)) (lib.attrValues sites.shapes)) every-pair);

  a-new-revision = let
    of = modified: units-of (config-of (sites.site-at modified sites.shapes.lone-cloudflare-relayed.conf));
    before = of 1;
    after = of 2;
  in map (unit: "changing only the revision restarts ${unit}") (lib.filter (unit: before.${unit} != after.${unit}) (lib.attrNames before));

  a-new-host = let address = shape: (config-of shape).site.mesh.addresses.alpha; in
    lib.optional (address sites.shapes.lone-bunny-hosted != address sites.shapes.three-cloudflare-relayed) "alpha's mesh address changes when hosts are added";

  tinkered = let config = config-of sites.tinkered; in
    lib.optional (!lib.any (endpoint: endpoint.name == "Noticeboard") config.services.gatus.settings.external-endpoints) "the site's own app is not on its status page"
    ++ lib.optional (config.systemd.services.librespeed.description != "The site's own speed test") "the site's own speedtest does not replace the default one"
    ++ lib.optional (config.systemd.services.memos.serviceConfig.Nice or null != 5 || config.site.apps.memos.name != "Memos") "the site's own memos does not build on the original"
    ++ lib.optional (!lib.elem "lldap-groups" config.site.apps.lldap.clients) "the site's own app replaces LLDAP's clients instead of adding to them";

  excused = let
    broken-in = exceptions: import ../site/broken-rules.nix { inherit lib; } (config-of (sites.lone
      (_: [ { systemd.tmpfiles.rules = [ "d /var/lib/shared 0777 root root -" ]; } ]) { rule-exceptions = exceptions; }));
    problem = "tmpfiles: /var/lib/shared is world-writable";
  in lib.optional (broken-in { } != [ "alpha: world-writable: ${problem}" ]) "a broken rule is not reported"
    ++ lib.optional (broken-in { world-writable.${problem} = "a test"; } != [ ]) "site.rule-exceptions does not excuse a problem";
}
