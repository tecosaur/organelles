{ config, lib, pkgs, site-lib, ... }:

let
  inherit (config.site) home;
  # A condition in Caddy's templates: whether the visitor's groups may use an app
  access-of = app:
    "(or (not $groups) (any ${lib.concatMapStringsSep " " (group: ''(contains "${group}" $groups)'') (site-lib.groups-of app)}))";
  app-variables = lib.concatMapAttrs (name: app: let
    prefix = lib.toUpper (lib.replaceStrings [ "-" ] [ "_" ] name);
  in {
    "${prefix}_SUBDOMAIN" = if app.enabled then app.subdomain else "<unknown>";
    "${prefix}_URL" = if app.enabled then app.domain else config.site.domain;
    "${prefix}_ACCESS" = if app.enabled then access-of app else "false";
    "${prefix}_ENABLED" = lib.boolToString app.enabled;
  }) config.site.apps;
  enabled-apps = lib.filter (app: app.enabled) (lib.attrValues config.site.apps);
  static-root = pkgs.runCommand "static-root" { nativeBuildInputs = [ pkgs.gettext ]; } ''
      export DOMAIN='${config.site.domain}'
      export ACCENT='${config.site.accent.primary}'
      export TAGLINE=${lib.escapeShellArg home.tagline}
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (name: value: "export ${name}='${value}'") app-variables)}
      export APPS_TEXT=$(cat <<'HEREDOC'
      ${lib.concatStringsSep "\n" (map (app: "• ${app.name} (${app.description})") enabled-apps)}
      HEREDOC
      )
      apply_template() {
          for file in "$@"; do
              tmpout=$(mktemp)
              envsubst '$DOMAIN $ACCENT $TAGLINE $APPS_TEXT $WELCOME $GUIDES ${lib.concatMapStringsSep " " (name: "\$${name}") (lib.attrNames app-variables)}' < "$file" > "$tmpout"
              mv "$tmpout" "$file"
          done
      }
      mkdir -p $out
      cp -r ${config.site.assets}/site-root/* $out
      cd $out
      cp ${home.text} index.txt
      cat ${home.welcome} ${lib.optionalString config.site.apps.authelia.enabled "login.html"} > welcome-public.html
      apply_template index.txt welcome-public.html welcome-private.html
      cp index.html index-public.html
      export WELCOME=`sed 's/^/            /g' welcome-public.html`
      apply_template index-public.html
      cp index.html index-private.html
      export WELCOME=`sed 's/^/            /g' welcome-private.html`
      apply_template index-private.html
      rm index.html login.html welcome-public.html welcome-private.html
      touch guides.html
      ${lib.concatMapStrings (app: ''
        URL=${lib.escapeShellArg app.domain} SUBDOMAIN=${lib.escapeShellArg app.subdomain} \
          ACCESS=${lib.escapeShellArg (access-of app)} envsubst '$URL $SUBDOMAIN $ACCESS' < ${app.guide} >> guides.html
      '') (lib.filter (app: app.guide != null) enabled-apps)}
      export GUIDES=`sed 's/^/            /g' guides.html`
      rm guides.html
      apply_template services.html
    '';
in {
  services.caddy = {
      virtualHosts.${config.site.domain}.extraConfig = lib.concatLines (lib.mapAttrsToList
        (name: url: "redir /.well-known/${name} ${url}") config.site.well-known) + ''
        @browser-auth {
            header User-Agent *Mozilla*
            header Cookie *authelia_session*
        }
        @browser header User-Agent *Mozilla*
        try_files {path} {path}.html
        templates
        root ${static-root}
        route {
            handle /reload {
                header Clear-Site-Data "\"cache\""
                redir * /
            }
            handle @browser-auth {
                import auth
                file_server {
                    index index-private.html
                }
            }
            file_server @browser {
                index index-public.html
            }
            file_server {
                index index.txt
            }
        }
        '';
  };
}
