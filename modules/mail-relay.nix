{ config, lib, pkgs, ... }:

# In place of the mail app, on a site with a relay but no mail domains: apps submit to the same
# loopback port, and their mail goes straight to the relay.

let
  inherit (config.site.mail) domains relay;
  inherit (config.site.apps.mail) ports secrets;
  # 1.8.33 is the first whose msmtpd accepts RSET, which Authelia sends after each message
  msmtp = pkgs.msmtp.binaries.overrideAttrs (final: _: {
    version = "1.8.34";
    src = pkgs.fetchFromGitHub {
      owner = "marlam";
      repo = "msmtp";
      tag = "msmtp-${final.version}";
      hash = "sha256-0gDCnpgdrGLM7TSODlkiNqqDwfUgfTH8BMH1Q4DKxdk=";
    };
  });
  account = pkgs.writeText "msmtprc" ''
    account default
    host ${relay.host}
    port ${toString relay.port}
    tls on
    tls_starttls ${if relay.port == 465 then "off" else "on"}
    auth on
    ${lib.optionalString (lib.isString relay.username) "user ${relay.username}"}
    passwordeval "cat ${secrets.mail-relay-password.credentials.mail-relay}"
    ${lib.optionalString (relay.from != null) ''
      from ${relay.from}
      allow_from_override off
      set_from_header on
    ''}
  '';
in {
  config = lib.mkIf (domains == { } && relay != null) {
    site.dns.records = relay.records;
    # The mail app is not enabled here, so its listeners are not confined
    site.ports.mail-relay = ports.submission-local;
    systemd.services.mail-relay = {
      description = "Pass apps' mail to the relay";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      sandboxed = true;
      serviceConfig = {
        # %%F is msmtpd's envelope sender, escaped for systemd
        ExecStart = "${msmtp}/bin/msmtpd --port=${toString ports.submission-local.port} --log=syslog "
          + "--command='${msmtp}/bin/msmtp --file=${account} ${lib.optionalString (lib.isAttrs relay.username) ''--user="$(cat ${secrets.mail-relay-username.credentials.mail-relay})" ''}--from=%%F --'";
        DynamicUser = true;
        Restart = "on-failure";
      };
    };
  };
}
