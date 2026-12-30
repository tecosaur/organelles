{ config, lib, ... }:

# Jellyfin's search, through the shared Meilisearch. The plugin comes from the
# repository below, and rebuilds its index on every start.

let
  jellyfin-env = "/run/jellyfin/meilisearch.env";
  # The plugin's index is the server's name, and a reindex builds <index>_rebuild beside it
  index = lib.replaceStrings [ " " ] [ "-" ] config.services.declarative-jellyfin.system.serverName;
in {
  site.meilisearch.keys.jellyfin = [ "${index}*" ];

  services.declarative-jellyfin.system.pluginRepositories = [
    {
      tag = "RepositoryInfo";
      content = {
        Name = "Meilisearch";
        Url = "https://raw.githubusercontent.com/arnesacnussem/jellyfin-plugin-meilisearch/refs/heads/master/manifest.json";
      };
    }
  ];

  # MEILI_URL and MEILI_MASTER_KEY (any key will do) override the plugin's settings page
  systemd.services.jellyfin = {
    wants = [ "meilisearch-keys.service" ]; # not requires: Jellyfin's own search works without it
    after = [ "meilisearch-keys.service" ];
    environment.MEILI_URL = config.site.meilisearch.url;
    preStart = ''
      umask 077
      echo "MEILI_MASTER_KEY=$(cat '${config.site.apps.jellyfin.secrets.meilisearch.credential}')" > '${jellyfin-env}'
    '';
    serviceConfig = {
      RuntimeDirectory = "jellyfin";
      RuntimeDirectoryMode = "0700";
      # preStart writes this, and the dash lets preStart itself run without it
      EnvironmentFile = "-${jellyfin-env}";
    };
  };
}
