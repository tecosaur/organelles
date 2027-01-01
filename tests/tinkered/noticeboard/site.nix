{ site-lib, ... }:

{
  options.site.apps.noticeboard = site-lib.mkAppOption {
    name = "Noticeboard";
    homepage = "https://example.org";
    description = "an app of the site's own";
    subdomain = "notices";
    port = 8999;
    health.path = "/";
    auth.access = { };
  };
  config.site.apps = {
    lldap.clients = [ "noticeboard" ];
    sftpgo.secrets.admin-password.units = [ "noticeboard" ];
  };
}
