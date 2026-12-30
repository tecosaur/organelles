{ config, lib, pkgs, ... }:

let
  app = config.site.apps.forgejo;
  forgejo-user = "git";
  custom-dir = "${app.dir}/custom";
  landing-page = pkgs.writeText "home.tmpl" ''
    {{template "base/head" .}}
    <div class="page-content home">
      <div class="ui stackable middle very relaxed page grid">
        <div class="sixteen wide center aligned centered column">
          <div class="hero">
            ${builtins.readFile app.landing-page}
          </div>
        </div>
      </div>
    </div>
    {{template "base/footer" .}}
  '';
  catppuccinThemes = pkgs.fetchzip {
    url = "https://github.com/catppuccin/gitea/releases/download/v0.4.1/catppuccin-gitea.tar.gz";
    sha256 = "sha256-14XqO1ZhhPS7VDBSzqW55kh6n5cFZGZmvRCtMEh8JPI=";
    stripRoot = false;
  };
  catppuccinAutoThemes = pkgs.runCommand "catppuccin-auto-themes" { } ''
    mkdir -p $out
    for light in ${catppuccinThemes}/theme-catppuccin-latte-*.css; do
      for flavour in frappe macchiato mocha; do
        dark="''${light/latte/$flavour}"
        printf "@media (prefers-color-scheme: dark) {\n%s\n}\n\n@media (prefers-color-scheme: light){\n%s\n}" \
          "$(cat "$dark")" "$(cat "$light")" > "$out/$(basename "$dark")"
      done
    done
  '';
  captcha-config = lib.optionalString app.qa-captcha.enabled (let
    captcha-page = pkgs.writeText "captcha.html" (
      builtins.replaceStrings
        ["$ACCENT" "$QUESTIONS"]
        [config.site.accent.primary
         (lib.concatMapStringsSep "\n                        " (q: "<li>${q}</li>") app.qa-captcha.questions)]
        (builtins.readFile ./captcha.html)
    );
    captcha-dir = pkgs.runCommand "forgejo-captcha" {} ''
      mkdir -p $out
      cp ${captcha-page} $out/captcha.html
    '';
  in
    ''
      @challenge {
          header !git-protocol
          not header Cookie *authelia_session=*
          not path *.git* *.bundle *.zip *.tar.gz /info/refs /git-upload-pack /git-receive-pack
          not path *summary-card
          not path / /assets/* /favicon.ico /favicon.svg /explore/repos /repo-avatars/*
          not path /user/login /user/oauth2/authelia
          not {
              not header User-Agent *meta*
              not header User-Agent *Mozilla*
          }
          ${lib.concatMapStringsSep "\n    " (ans: "not header Cookie *caddy_qa_captcha=${ans}*") app.qa-captcha.answers}
      }


      log_append captcha_answer {http.request.cookie.caddy_qa_captcha}

      route @challenge {
          # a same-site path only, so a crafted link can't redirect off-site
          @captcha_submit {
              method GET
              path /captcha
              query answer=*
              expression `{query.next}.matches("^/([^/\\\\]|$)")`
          }
          handle @captcha_submit {
              header Set-Cookie "caddy_qa_captcha={query.answer}; Path=/; Max-Age=31536000; HttpOnly; SameSite=Lax; Secure"
              redir {query.next} 302
          }
          log_append captcha_redirect "true"
          @capcha_viable {
              header Accept *text/html*
          }
          route @capcha_viable {
              rewrite * /captcha.html
              header Cache-Control "no-store"
              templates
              file_server {
                  root ${captcha-dir}
                  status 401
              }
          }
          respond 401
      }
    '');
in {
  site.apps.forgejo.enabled = true;

  # setting the sign-in source's secret, in preStart, fetches Authelia's discovery document
  services.authelia-online.units = [ "forgejo" ];
  systemd.services.forgejo = {
    # aggressive scraping can otherwise stall the whole host
    serviceConfig = {
      MemoryAccounting = true;
      MemoryHigh = "768M";
      MemoryMax = "1G";
      MemorySwapMax = "1G";
      CPUAccounting = true;
      CPUQuota = "100%";
    };
    preStart = lib.mkAfter ''
      source=$(${lib.getExe config.services.forgejo.package} admin auth list | ${lib.getExe pkgs.gawk} '$2 == "authelia" { print $1 }')
      if [ -n "$source" ]; then
        ${lib.getExe config.services.forgejo.package} admin auth update-oauth --id "$source" \
          --secret "$(< ${app.auth.clients.forgejo.secret.credential})"
      else
        echo "forgejo: no authentication source named authelia, so no client secret to set" >&2
      fi
    '';
  };

  services.forgejo = {
    enable = true;
    package = pkgs.forgejo;
    user = forgejo-user;
    group = forgejo-user;
    stateDir = app.dir;
    database = {
      type = "postgres";
      name = forgejo-user;
      user = forgejo-user;
    };
    lfs.enable = true;
    settings = {
      DEFAULT.APP_NAME = app.site-name;
      server = {
        DOMAIN = app.domain;
        ROOT_URL = app.url;
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = app.port;
        SSH_DOMAIN = app.domain;
      };
      mailer = {
        ENABLED = true;
        PROTOCOL = "smtp";
        FROM = config.site.mail.connections.forgejo.from;
        SMTP_ADDR = config.site.mail.connections.forgejo.host;
        SMTP_PORT = config.site.mail.connections.forgejo.port;
      };
      service = {
        REGISTER_EMAIL_CONFIRM = false;
        DISABLE_REGISTRATION = false;
        ALLOW_ONLY_EXTERNAL_REGISTRATION = true;
        SHOW_REGISTRATION_BUTTON = false;
      };
      openid = {
        ENABLE_OPENID_SIGNIN = false;
        ENABLE_OPENID_SIGNUP = false;
        WHITELISTED_URIS = config.site.apps.authelia.domain;
      };
      oauth2_client = {
        ENABLE_AUTO_REGISTRATION = true;
        ACCOUNT_LINKING = "auto";
        OPENID_CONNECT_SCOPES = "openid email profile groups";
        USERNAME = "preferred_username";
      };
      indexer = {
        REPO_INDEXER_ENABLED = true;
        REPO_INDEXER_EXCLUDE = "**.pdf, **.png, **.jpeg, **.jpm, **.svg, **.webm";
      };
      repository = {
        DEFAULT_PRIVATE = "public";
        DEFAULT_PUSH_CREATE_PRIVATE = false;
        ENABLE_PUSH_CREATE_USER = true;
        PREFERRED_LICENSES = "GPL-3.0-or-later,MIT";
        DEFAULT_REPO_UNITS = "repo.code,repo.issues,repo.pulls";
      };
      # "repository.mimetype_mapping" = {
      #   ".org" = "text/org";
      # };
      # actions = {
      #   ENABLED = true;
      # };
      ui = {
        GRAPH_MAX_COMMIT_NUM = 200;
        THEME_COLOR_META_TAG = "#609926";
        DEFAULT_THEME = "gitea-auto";
        THEMES = lib.concatStringsSep "," ([
          "forgejo-auto"
          "forgejo-light"
          "forgejo-dark"
          "gitea-auto"
          "gitea-light"
          "gitea-dark"
          "forgejo-auto-deuteranopia-protanopia"
          "forgejo-light-deuteranopia-protanopia"
          "forgejo-dark-deuteranopia-protanopia"
          "forgejo-auto-tritanopia"
          "forgejo-light-tritanopia"
          "forgejo-dark-tritanopia"
        ] ++ map (name: lib.removePrefix "theme-" (lib.removeSuffix ".css" name))
          (builtins.attrNames (builtins.readDir catppuccinAutoThemes)));
      };
      "ui.meta" = {
        DESCRIPTION = app.site-description;
      };
      federation = {
        ENABLED = true;
      };
    };
  };

  users.users.${forgejo-user} = {
    home = app.dir;
    useDefaultShell = true;
    group = forgejo-user;
    isSystemUser = true;
  };

  users.groups.${forgejo-user} = {};

  users.users.caddy.extraGroups = [ forgejo-user ];

  systemd.tmpfiles.rules = lib.optional (app.landing-page != null)
    "L+ ${custom-dir}/templates/home.tmpl - - - - ${landing-page}"
  ++ [
    "L+ ${custom-dir}/public/assets/img/site-logo.svg - - - - ${config.site.assets}/site-root/logo.svg"
    "L+ ${custom-dir}/public/assets/img/logo.svg - - - - ${config.site.assets}/forgejo/favicon.svg"
    "L+ ${custom-dir}/public/assets/img/logo.png - - - - ${config.site.assets}/forgejo/favicon.png"
    "L+ ${custom-dir}/public/assets/img/favicon.svg - - - - ${config.site.assets}/forgejo/favicon.svg"
    "L+ ${custom-dir}/public/assets/img/favicon.png - - - - ${config.site.assets}/forgejo/favicon.png"
    "L+ ${custom-dir}/public/assets/img/apple-touch-icon.png - - - - ${config.site.assets}/forgejo/favicon.png"
    "L+ ${custom-dir}/public/assets/img/avatar_default.png - - - - ${config.site.assets}/forgejo/avatar-default.png"
    "L+ ${custom-dir}/public/assets/css - - - - ${catppuccinAutoThemes}"
    "L+ ${custom-dir}/public/robots.txt - - - - ${./robots.txt}"
  ];

  services.caddy = let
    to-identifier = lib.stringAsChars (c: if builtins.match "[A-Za-z0-9_]" c != null then c else "_");
    served-repos = map ({ repo, rev, subdomain, path }: let
      user-repo = lib.removeSuffix ".git" repo;
    in {
      inherit rev;
      repo = "${user-repo}.git";
      subdomain = lib.removeSuffix "." subdomain;
      path = if path != null then lib.removeSuffix "/" (lib.removePrefix "/" path) else user-repo;
      fs = "git_${dirOf user-repo}_${to-identifier (baseNameOf user-repo)}_${to-identifier rev}";
    }) app.served-repositories;
    user-redirect-config = lib.optionalString (app.default-user-redirect != null) (let
      user = app.default-user-redirect;
    in
      ''
      @not_${user} {
          not path /${user}/*
          not header Cookie *caddy_${user}_redirect=true*
      }
      handle @not_${user} {
          rewrite /user/login /user/oauth2/authelia
          reverse_proxy 127.0.0.1:${toString app.port} {
              @404 status 404
              handle_response @404 {
                  header +Set-Cookie "caddy_${user}_redirect=true; Max-Age=5"
                  redir * /${user}{uri}
              }
          }
      }
      @${user}_redirect {
          path /${user}/*
          header Cookie *caddy_${user}_redirect=true*
      }
      handle @${user}_redirect {
          reverse_proxy 127.0.0.1:${toString app.port} {
              @404 status 404
              handle_response @404 {
                  header +Set-Cookie "caddy_${user}_redirect=true; Max-Age=0"
                  handle_path /${user}/* {
                      redir * {uri}
                  }
              }
          }
      }
      '');
  in {
    globalConfig = lib.mkAfter (lib.concatMapStringsSep "\n" (e:
      ''
      filesystem ${e.fs} git {
          repository ${app.dir}/repositories/${e.repo}
          revision ${e.rev}
      }
      '') served-repos);
    virtualHosts = lib.mapAttrs' (subdomain: entries:
      lib.nameValuePair "${subdomain}.${config.site.domain}" {
        extraConfig = lib.concatMapStrings (e: ''
          redir /${e.path} /${e.path}/
          handle_path /${e.path}/* {
              fs ${e.fs}
              file_server
          }

        '') entries + ''
          handle {
              respond 404
          }
        '';
      }) (lib.groupBy (e: e.subdomain) served-repos)
    // {
      "git.${config.site.domain}".extraConfig =
        "redir ${app.url}{uri} 301";
      # handles are tried in order, so the catch-all goes last
      "${app.domain}".extraConfig = ''
        route {
        ${captcha-config}${user-redirect-config}
        handle {
            rewrite /user/login /user/oauth2/authelia
            reverse_proxy 127.0.0.1:${toString app.port}
        }
        }
      '';
    };
  };
}
