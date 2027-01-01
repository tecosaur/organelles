{ config, lib, pkgs, site-lib, ... }:

# Stalwart, its sign-in through Authelia, and the mail records dns-pooler asserts. Each start
# applies the settings through stalwart-provision.nix, leaving no standing administrator.

let
  app = config.site.apps.mail;
  user = "stalwart";
  hostname = app.domain;
  log-dir = "/var/log/stalwart";
  # Stalwart's default
  max-message-bytes = 104857600;
  filing-script = "filing";
  dkim-selector = "stalwart";
  mta-sts = { mode = "enforce"; max-age-seconds = 86400; mx = [ hostname ]; };
  inherit (config.site) databases domain ports;
  inherit (config.site.mail) addressing blob-store oidc relay;
  this-host = config.site.server.host;
  package = pkgs.stalwart_1;
  cli = pkgs.stalwart-cli;
  public-ports = lib.mapAttrs (_: listener: listener.port) (lib.filterAttrs (_: listener: listener.exposure == "public") app.ports);
  dkim-domains = map (d: d.name) (lib.filter (d: d.signs) addressing.domains);
  credential = secret: secret.credentials.stalwart;
  file = secret: { "@type" = "File"; filePath = credential secret; };
  auth-domain = lib.removePrefix "https://" oidc.issuer;
  record = name: type: value: { inherit name type value; };
  base-settings = pkgs.writeText "stalwart-settings.ndjson" (import ./stalwart-settings.nix { inherit lib; } addressing {
    inherit domain hostname public-ports dkim-selector max-message-bytes filing-script log-dir mta-sts;
    mesh-address = config.site.mesh.addresses.${this-host};
    acme = { contact = "postmaster@${domain}"; dns = { inherit (config.site.dns) provider; key = credential config.site.dns.key; }; };
    # A lone Stalwart keeps it in memory, with nothing to coordinate
    in-memory-store = if !databases.replicated then { "@type" = "Default"; } else {
      "@type" = "RedisSentinel";
      urls = lib.genAttrs (map (host: "redis://${host}.internal:${toString ports.ha-sentinel.port}") config.site.ha.voters) (_: true);
      serviceName = "ha";
      authUsername = user;
      authSecret = file config.site.secrets.valkey-stalwart;
      # Sentinel takes the shared password, as the default user
      sentinelSecret = file config.site.secrets.valkey-default;
    };
    coordinator."@type" = if databases.replicated then "Default" else "Disabled";
    blob-store = {
      "@type" = "S3";
      inherit (blob-store) bucket;
      region = { "@type" = "Custom"; url = blob-store.endpoint; inherit (blob-store) region; };
      accessKeyId = { "@type" = "Value"; value = blob-store.access-key-id; };
      secretKey = file blob-store.secret;
      timeout = blob-store.timeout-seconds * 1000;
    };
    search-store = {
      "@type" = "Meilisearch";
      inherit (config.site.meilisearch) url;
      httpAuth = { "@type" = "Bearer"; bearerToken = file app.secrets.meilisearch-stalwart; };
    };
    inherit oidc;
    dkim-keys = lib.genAttrs dkim-domains (name: credential app.secrets."dkim-${name}");
    http-port = app.port;
    submission-port = app.ports.submission-mesh.port;
    app-senders = lib.mapAttrsToList (name: _: config.site.mail.connections.${name}.from)
      (lib.filterAttrs (_: app: app.mail != null && app.mail.sender != null) config.site.apps);
    inherit (config.site.mail) contact;
    web-ui = { bundle = "file://${package.webui}/webui.zip"; client-id = oidc.web-ui-client; };
    relay = if relay == null then null else {
      inherit (relay) host port;
      username = if lib.isString relay.username then relay.username else "@relay-username@";
      secret-file = credential app.secrets.mail-relay-password;
    };
  });
  has-spamhaus-key = builtins.pathExists app.secrets.spamhaus-key.file;
  # Copies of Stalwart's own rules, as its updates would undo an edit
  settings = if !has-spamhaus-key then base-settings else pkgs.runCommand "stalwart-settings.ndjson" { nativeBuildInputs = [ pkgs.jq ]; } ''
    gzip -dc ${package.spam-filter}/spam-filter-rules.json.gz | jq -ce '
      .SpamDnsblServer | map(select(.name | IN("STWT_RBL_SPAMHAUS_IP", "STWT_DBL_SPAMHAUS_DOMAIN")))
      | if length == 2 then . else error("the Spamhaus rules have been renamed") end
      | map(.enable = false,
          (.name |= sub("STWT"; "KEYED") | .zone.else |= sub("(?<list>zen|dbl)\\.spamhaus\\.org"; "@spamhaus-key@.\(.list).dq.spamhaus.net")))
      | { "@type": "upsert", object: "SpamDnsblServer", matchOn: ["name"], value: (map({ (.name): . }) | add) }
    ' | cat ${base-settings} - > $out
    grep -q "@spamhaus-key@.zen.dq.spamhaus.net" $out && grep -q "@spamhaus-key@.dbl.dq.spamhaus.net" $out
  '';
  provision = import ./stalwart-provision.nix { inherit lib pkgs; } {
    inherit package cli addressing filing-script;
    http-port = app.port;
    recovery-port = app.ports.stalwart-recovery.port;
    spamhaus-key-file = if has-spamhaus-key then credential app.secrets.spamhaus-key else "/dev/null";
    relay-username-file = if app.secrets ? mail-relay-username then credential app.secrets.mail-relay-username else "/dev/null";
  };
  start = pkgs.writeShellApplication {
    name = "stalwart-start";
    runtimeInputs = with pkgs; [ coreutils curl jq postgresql systemd ];
    text = ''
      # What other units and hosts provide is waited for, in the unit's status, never failed on
      await() {
        local what="$1"
        shift
        "$@" && return
        echo "stalwart: waiting for $what"
        systemd-notify --status="Waiting for $what" || true
        until "$@"; do sleep 2; done
      }
      # A directory Stalwart cannot load at start stays unavailable until it restarts
      await "Authelia at ${oidc.issuer}" curl -sf -o /dev/null --max-time 5 ${oidc.issuer}/.well-known/openid-configuration
      # the unit is restarted once site.databases.servers.primary-env names it
      await "the primary to be named" test -n "''${PGHOST:-}"
      # The leader creates the roles its own generation lists, so a host deployed before it waits
      has_database() { PGCONNECT_TIMEOUT=5 psql -w -d ${user} -Atqc 'SELECT 1' >/dev/null 2>&1; }
      await "$PGHOST to create the ${user} database, as it does once it runs this generation" has_database
      # Provisioning skips anything that needs the blob store until the next start
      give_up_at=$((SECONDS + 180))
      has_blob_store() {
        local status
        [ $SECONDS -lt $give_up_at ] || return 0
        status=$(curl -sI -o /dev/null -w '%{http_code}' --max-time 5 --aws-sigv4 aws:amz:${blob-store.region}:s3 \
          -K <(printf 'user = "${blob-store.access-key-id}:%s"' "$(<${credential blob-store.secret})") \
          ${blob-store.endpoint}/${blob-store.bucket}/none) || return
        [ "$status" = 404 ]
      }
      [ -s "$STATE_DIRECTORY/applied-settings.ndjson" ] || await "the blob store at ${blob-store.endpoint}" has_blob_store
      jq -n --arg host "$PGHOST" --argjson port "$PGPORT" '{
        "@type": "PostgreSql", $host, $port,
        database: "${user}", authUsername: "${user}", authSecret: {"@type": "None"}
      }' >"$RUNTIME_DIRECTORY/config.json"
      # The previous generation's settings, which the provisioner retracts against until it has its own record
      previous_settings() {
        local current link start
        current=$(readlink -f /run/current-system)
        for link in $(printf '%s\n' /nix/var/nix/profiles/system-*-link | sort -rV); do
          [ "$(readlink -f "$link")" != "$current" ] || continue
          start=$(sed -n 's/^ExecStart=//p' "$link/etc/systemd/system/stalwart.service" 2>/dev/null) || return 0
          grep -so '/nix/store/[a-z0-9]*-stalwart-settings\.ndjson' "$start" | head -1 || true
          return 0
        done
      }
      ${lib.getExe provision} ${settings} "$(previous_settings)"
      systemd-notify --status= || true
      exec ${lib.getExe package} --config "$RUNTIME_DIRECTORY/config.json"
    '';
  };
in {
  config = lib.mkMerge [ {
    site.mail.dkim = lib.genAttrs dkim-domains (name: { selector = dkim-selector; record = site-lib.read-companion "keys/dkim-${name}.txt"; });
    site.meilisearch.keys.stalwart = [ "st_*" ];
    # TXT data stays unquoted: each adapter splits it into strings itself
    site.dns.records =
      map (name: record name "MX" "10 ${hostname}.") [ "@" "*" "www" ]
      ++ [
        (record "@" "TXT" "v=spf1 ${if relay == null then "mx" else relay.spf} ~all")
        (record "_dmarc" "TXT" "v=DMARC1; p=reject")
        # The id need only change with the policy; Stalwart's own is a Rust hash, which isn't stable
        (record "_mta-sts" "TXT" "v=STSv1; id=${builtins.substring 0 16 (builtins.hashString "sha256" (builtins.toJSON mta-sts))}")
      ]
      ++ lib.concatLists (lib.mapAttrsToList (sending-domain: key:
        let fqdn = "${key.selector}._domainkey.${sending-domain}";
        in lib.optional (lib.hasSuffix ".${domain}" fqdn)
          (record (lib.removeSuffix ".${domain}" fqdn) "TXT" key.record))
        config.site.mail.dkim)
      # Ports that Stalwart listens on publicly, and Caddy's for JMAP
      ++ lib.mapAttrsToList (name: port: record name "SRV" "0 1 ${toString port} ${hostname}.") {
        "_imaps._tcp" = 993;
        "_submissions._tcp" = 465;
        "_jmap._tcp" = 443;
      }
      ++ lib.optionals (relay != null) relay.records;
  } (lib.mkIf databases.may-serve {
    assertions = [
      {
        assertion = max-message-bytes <= blob-store.max-object-bytes;
        message = "mail: Stalwart takes messages of ${toString max-message-bytes} bytes, more than its blob store's ${toString blob-store.max-object-bytes}";
      }
      {
        assertion = config.site.mail.domains ? ${domain};
        message = "mail: Stalwart's default domain ${domain} is not in site.mail.domains; add site.mail.domains.\"${domain}\"";
      }
      {
        assertion = config.services.authelia.instances.main.enable or false;
        message = "mail: ${config.site.server.host} may run Stalwart but not Authelia, which Stalwart signs in through; import the auth module there";
      }
    ];
    services.authelia.instances.main.settings = {
      # Stalwart is never granted email, so without the claim it refuses the sign-in
      definitions.user_attributes.${oidc.account-claim}.expression = addressing.sign-in.account;
      identity_providers.oidc = {
        scopes.${oidc.account-claim}.claims = [ oidc.account-claim ];
        claims_policies.${oidc.claims-policy} = {
          custom_claims.${oidc.account-claim} = { };
          # name too, so Stalwart finds every claim it wants in the token and never asks userinfo
          access_token = [ oidc.account-claim "name" ];
        };
        # Every sign-in that yields a refresh token asks for consent, so Bulwark's lasts
        lifespans.custom.${oidc.lifespan}.refresh_token = "30d";
        authorization_policies.${oidc.authorization-policy} = {
          default_policy = "deny";
          # An empty subject would admit everyone
          rules = lib.optional (addressing.sign-in.subjects != [ ]) { policy = "two_factor"; subject = addressing.sign-in.subjects; };
        };
      };
    };
    # Every OIDC app on this host, not only mail, then fetches discovery and JWKS from the local Authelia
    networking.hosts = {
      "127.0.0.1" = [ auth-domain ];
      "::1" = [ auth-domain ];
    };
    site.apps.mail.enabled = true;
    users.users.${user} = {
      isSystemUser = true;
      group = user;
    };
    users.groups.${user} = { };
    services.databases.track-primary = [ "stalwart" ];
    environment.systemPackages = [ cli ];
    # Stalwart rotates its log daily but never deletes one
    systemd.tmpfiles.rules = [ "e ${log-dir} - - - 30d" ];
    systemd.services.stalwart = {
      description = "Stalwart mail server";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" "authelia-main.service" "s3-overflow.service" ]
        ++ lib.optional databases.replicated "valkey-ha.service";
      environment = {
        STALWART_PUBLIC_URL = "https://${hostname}";
        STALWART_ROLE = if this-host == databases.primary then "scheduler" else "worker";
        # Default roles are made once, at the first start, so each start gives them the permissions
        # releases since have added
        STALWART_UPDATE_ROLE_PERMISSIONS = "true";
      };
      sandboxed = true;
      serviceConfig = {
        # Started once exec'd, so waits never hold a deploy
        Type = "exec";
        # So the start script can report what it waits for
        NotifyAccess = "all";
        User = user;
        Group = user;
        ExecStart = lib.getExe start;
        KillSignal = "SIGINT";
        Restart = "always";
        RestartSec = "10s";
        LimitNOFILE = 65536;
        RuntimeDirectory = "stalwart";
        RuntimeDirectoryMode = "0700";
        CacheDirectory = "stalwart";
        CacheDirectoryMode = "0700";
        # The settings last applied, against which the next start retracts
        StateDirectory = "stalwart";
        StateDirectoryMode = "0700";
        LogsDirectory = "stalwart";
        LogsDirectoryMode = "0700";
        AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
        CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
      };
      # Unmet prerequisites are retried for as long as they last
      startLimitIntervalSec = 0;
    };
    site.status.units = lib.mapAttrsToList (name: port: {
      id = "stalwart-${name}";
      name = "Mail, ${name} on ${toString port}";
      unit = "stalwart.service";
      command = [ (lib.getExe pkgs.netcat-openbsd) "-z" "-w" "3" "127.0.0.1" (toString port) ];
    }) public-ports;
  }) ];
}
