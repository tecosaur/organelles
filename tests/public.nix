# What a site exposes publicly. Maintained by hand, so that changes are reviewed
{
  ports = {
    site = { tcp = [ 22 80 443 ]; udp = [ 443 41641 51820 ]; };
    mail.tcp = [ 25 465 587 993 4190 ];
    sftpgo.tcp = [ 2022 ];
    transmission.tcp = [ 58193 ];
    # only answers private addresses
    lan-resolver = { tcp = [ 53 ]; udp = [ 53 ]; };
    # open on every host if the site runs Headscale
    everywhere.headscale = { tcp = [ 40108 ]; udp = [ 40108 ]; };
    units.slimserver = { tcp = [ 3483 9000 9090 ]; udp = [ 3483 5353 ]; };
  };
  without-sign-in = {
    authelia = "provides the sign-in";
    gatus = "public status page";
    home-assistant = "has its own accounts, which its mobile apps require";
    koito = "public profile; editing requires its own login";
    lldap = "has its own login, so that it works without Authelia";
    syncthing = "has its own login, using LLDAP";
  };
}
