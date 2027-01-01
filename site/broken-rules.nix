{ lib, rules ? import ./rules.nix { inherit lib; } }:

config: lib.concatLists (lib.mapAttrsToList (rule: problems:
  map (problem: "${config.site.server.host}: ${rule}: ${problem}") (lib.subtractLists
    (lib.attrNames ((import ./rule-exceptions.nix).${rule} or { } // config.site.rule-exceptions.${rule} or { })) problems))
  (rules config))
