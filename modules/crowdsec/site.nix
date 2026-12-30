{ config, lib, site-lib, ... }:

{
  config.site.ports.crowdsec-api = site-lib.local 8057 "crowdsec" [ "crowdsec-firewall-bouncer" "crowdsec-firewall-bouncer-register" ];
  config.site.secrets.crowdsec-enroll-key = { kind = "credential"; description = "CrowdSec console enrolment key"; inherit (config.site.ports.crowdsec-api) hosts; };
}
