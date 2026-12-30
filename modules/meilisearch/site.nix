{ config, lib, site-lib, ... }:

let
  inherit (config.site.meilisearch) host keys;
in {
  options.site.meilisearch = {
    host = lib.mkOption {
      type = lib.types.str;
      default = config.site.databases.primary;
      defaultText = lib.literalExpression "config.site.databases.primary";
      example = "nucleus";
      description = "The host that runs Meilisearch, where any `keys` are declared";
    };
    url = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "http://${host}.internal:${toString config.site.ports.meilisearch.port}";
      description = "Where every host reaches Meilisearch";
    };
    keys = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nonEmptyListOf lib.types.str);
      default = { };
      example = { stalwart = [ "st_*" ]; };
      description = ''
        Each client's key, by name, and the index patterns it may use. Its
        secret is declared with generate = "meilisearch", which makes
        keys/meilisearch-<name>.age and its .uid.
      '';
    };
  };

  config.site.ports.meilisearch = site-lib.mesh 7700 "meilisearch" { meilisearch-keys = [ host ]; } // { hosts = [ host ]; };
  config.site.secrets = lib.mkIf (keys != { }) {
    meilisearch-master = { kind = "key"; generate = "rand"; hosts = [ host ]; units = [ "meilisearch-keys" ]; };
  };
}
