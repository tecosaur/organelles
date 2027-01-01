# Checks that each site evaluates and passes the rules
{ lib, pkgs, sites, breakages }:

let
  rules = import ./rules.nix { inherit lib; };
  broken-in = import ../site/broken-rules.nix { inherit lib rules; };
  evaluates = system: builtins.unsafeDiscardStringContext system.config.system.build.toplevel.drvPath;
  check = name: site: let
    systems = lib.attrValues site.nixosConfigurations;
    broken = lib.concatMap (system: broken-in system.config) systems;
  in if broken != [ ] then throw "\n${lib.concatMapStrings (problem: "- ${problem}\n") broken}"
    else pkgs.writeText "evaluated-${name}" (lib.concatMapStrings evaluates (systems
      ++ lib.optionals (sites.shapes ? ${name}) (lib.attrValues site.minimalConfigurations)));
  catches = rule: let caught = (rules breakages.${rule}.config).${rule}; in
    if !breakages ? ${rule} then throw "tests/breakages.nix has no fault for ${rule}"
    else if lib.elem breakages.${rule}.problem caught then pkgs.writeText "catches-${rule}" ""
    else throw "${rule} did not catch its fault in tests/breakages.nix; it reported ${builtins.toJSON caught}";
in {
  catches = lib.mapAttrs (rule: _: catches rule) (rules sites.tinkered.nixosConfigurations.alpha.config);
  sites = lib.mapAttrs check (lib.mapAttrs' (app: lib.nameValuePair "alone-${app}") sites.alone // sites.shapes // { inherit (sites) own everything tinkered; });
}
