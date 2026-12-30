{ config, lib, site-lib, ... }:

# Every declared secret, installed on its hosts and loaded by each of its units as a credential

let
  this-host = config.site.server.host;
  # each secret with its app's hosts, the last default for where it is installed
  app-secrets = lib.concatLists (lib.mapAttrsToList (_: app: map (secret: { inherit secret; default-hosts = app.hosts; })
    (lib.attrValues app.secrets
     ++ lib.filter (secret: secret != null) (lib.mapAttrsToList (_: client: client.secret) app.auth.clients)))
    config.site.apps);
  all-secrets = app-secrets
    ++ map (secret: { inherit secret; default-hosts = config.site.hosts; }) (lib.attrValues config.site.secrets);
  hosts-of = { secret, default-hosts }: let
    unit-hosts = lib.optionals (lib.isAttrs secret.units) (lib.concatLists (lib.attrValues secret.units));
  in if secret.hosts != null then lib.unique (secret.hosts ++ unit-hosts)
    else if unit-hosts != [ ] then lib.unique unit-hosts
    else if secret.recipients != null then secret.recipients
    else default-hosts;
  # an optional secret whose file is missing turns off what uses it, so it is not installed
  installed = map (entry: entry.secret) (lib.filter (entry:
      lib.elem this-host (hosts-of entry)
      && (!entry.secret.optional || builtins.pathExists entry.secret.file))
    all-secrets);
  missing = map (secret: secret.path) (lib.filter (secret: !builtins.pathExists secret.file) installed);
  units-here = secret: if lib.isList secret.units then secret.units
    else lib.attrNames (lib.filterAttrs (_: hosts: lib.elem this-host hosts) secret.units);
in {
  options.site = {
    secrets = lib.mkOption {
      type = lib.types.attrsOf (site-lib.secret { });
      default = { };
      description = "The secrets that belong to no app, by file name";
    };
    secret-files = lib.mkOption {
      type = lib.types.attrsOf lib.types.attrs;
      readOnly = true;
      default = lib.listToAttrs (map ({ secret, ... }: lib.nameValuePair secret.path secret) all-secrets);
      description = ''
        Every secret, its apps' and the site's alike, by its path under
        secrets/: what agenix's rules, the scripts and checks read, and how
        code spanning several apps finds one by file.
      '';
    };
    secrets-in-use = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = lib.unique (map (entry: entry.secret.path)
        (lib.filter (entry: entry.default-hosts != [ ]) app-secrets ++ lib.filter (entry: hosts-of entry != [ ]) all-secrets));
      description = ''
        The paths in `secret-files` that a running app or some host uses, with
        those installed nowhere, as entered in the app by hand, and optional
        ones without a file: what `nix run .#secrets` offers to make.
        Known only in the flake's final evaluation, which says where apps run.
      '';
    };
  };

  config = {
    # only thrown when a file is read, as the secrets tool needs the names first
    age.secrets = lib.listToAttrs (map (secret: lib.nameValuePair secret.file-name {
      inherit (secret) owner group mode;
      file = lib.throwIf (missing != [ ])
        ("${this-host} needs secrets that do not exist: ${lib.concatMapStringsSep ", " (path: "secrets/${path}") missing}; "
          + "create them with `nix run .#secrets`, then `git add secrets`")
        secret.file;
    }) installed);

    systemd.services = lib.mkMerge (lib.concatMap (secret: map (unit: {
      ${unit}.serviceConfig.LoadCredential = [ "${secret.credential-name}:${secret.decrypted}" ];
    }) (units-here secret)) installed);

    # agenix only warns, but the switch hangs without the mesh key
    system.preSwitchChecks.secrets = ''
      identities=()
      for key in ${lib.escapeShellArgs config.age.identityPaths}; do
        [ ! -r "$key" ] || identities+=(--identity "$key")
      done
      unreadable=""
      for secret in ${lib.escapeShellArgs (map (secret: "${config.age.secrets.${secret.file-name}.file}:secrets/${secret.path}") installed)}; do
        ${config.age.ageBin} --decrypt "''${identities[@]}" --output /dev/null "''${secret%%:*}" 2>/dev/null || unreadable+=" ''${secret#*:}"
      done
      if [ -n "$unreadable" ]; then
        echo "${this-host} cannot decrypt$unreadable. Check that secrets/recipients.nix has its SSH host key:"
        cat ${lib.escapeShellArgs (map (key: "${key}.pub") config.age.identityPaths)} 2>/dev/null || true
        echo "Then re-encrypt the secrets with \`nix run .#secrets -- agenix -r\` and commit them."
        exit 1
      fi
    '';

    assertions = map (secret: {
      assertion = secret.recipients == null || lib.elem this-host secret.recipients;
      message = "site: secrets/${secret.path} is installed on ${this-host} but encrypted only to "
        + "${toString secret.recipients}; add ${this-host} to its recipients or narrow its units and hosts";
    }) installed
    ++ lib.concatMap (secret: map (unit: {
      assertion = let service = config.systemd.services.${unit}; in
        service.script != "" || service.serviceConfig ? ExecStart;
      message = "site: secrets/${secret.path} is loaded on ${this-host} by ${unit}, which runs no service here; "
        + "name the hosts each of its units runs on";
    }) (units-here secret)) installed
    ++ lib.mapAttrsToList (key: secrets: {
      assertion = lib.length secrets == 1;
      message = let unit = lib.head (lib.splitString ":" key); in
        "site: ${unit} on ${this-host} loads ${lib.concatMapStringsSep " and " (secret: "secrets/${secret.path}") secrets} "
        + "under one credential name, its secret's; rename one, keeping its file with file-name";
    }) (lib.groupBy (secret: "${secret.unit}:${secret.credential-name}")
      (lib.concatMap (secret: map (unit: secret // { inherit unit; }) (units-here secret)) installed));
  };
}
