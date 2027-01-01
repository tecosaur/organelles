modules: with modules; {
  common = [
    beszel-agent
    crowdsec
    mail
    vaultwarden
    zsh
  ];
  hosts = {
    golgi = {
      server = {
        authoritative = true;
        ipv6 = "2a01:4ff:f0:cc83";
      };
      modules = [
        authelia
        lldap
        beszel-hub
        fava
        hardware-hetzner
        headscale
        ntfy
        # mealie
        memos
        microbin
        rustical
        site-root
        syncthing
      ];
    };
    centrosome = {
      modules = [ hardware-oracle ];
    };
    nucleus = {
      server.resolver = {
        local-domains = [ "lan" ];
        serve-lan = true;
      };
      apps.llm.remotes = [ "tranquillity.lan:5521" ];
      modules = [
        authelia
        lldap
        data-mounts
        hardware-nas
        home-assistant
        dawarich
        forgejo
        immich
        llm
        lyrion
        paperless
        scrobbler
        scrutiny
        sftpgo
        site-root
        speedtest
        storyteller
        jellyfin
        transmission
        tandoor
        trek
        warracker
      ];
    };
  };
}
