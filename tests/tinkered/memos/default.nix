{ site-lib, ... }:

{
  imports = [ site-lib.originals.memos ];
  systemd.services.memos.serviceConfig.Nice = 5;
}
