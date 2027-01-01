# Runs the user-facing scripts in the build sandbox
{ lib, pkgs, mkSite }:

let
  sites = import ./sites.nix {
    inherit lib mkSite;
    secrets = lib.fileset.toSource { root = ./secrets; fileset = ./secrets/recipients.nix; };
  };
  secrets-test = site: env: script: pkgs.runCommand "secrets-test" ({
    nativeBuildInputs = with pkgs; [ age authelia git openssh openssl wireguard-tools ];
    tool = site.apps.x86_64-linux.secrets.program;
    used = site.nixosConfigurations.alpha.config.site.secrets-in-use;
    NIX_REMOTE = "dummy://";
  } // env) ''
    fail() { echo "FAILED: $*" >&2; exit 1; }
    new-repository() {
      cd "$(mktemp -d)"
      git init -q
      install -Dm 644 ${./secrets/recipients.nix} secrets/recipients.nix
    }
    secrets() { "$tool" "$@" < ${pkgs.writeText "answers" (lib.concatLines (lib.replicate 200 "tests-only-tests-only-tests-only-tests"))}; }
    made() { (cd secrets && find . -name '*.age' -printf '%P\n' | sort); }
    decrypt() { age -d -i ${./key} "secrets/$1" 2>/dev/null; }
    check-all-made() {
      printf '%s\n' $used | sort | diff - <(made) || fail "created secrets (>) differ from those in use (<)"
      for secret in $(made); do
        [ -n "$(decrypt $secret)" ] || fail "$secret is empty or cannot be decrypted"
      done
    }
    export HOME=$TMPDIR/home
    install -Dm 600 ${./key} $HOME/.ssh/id_ed25519
    install -Dm 644 ${./key.pub} $HOME/.ssh/id_ed25519.pub
    new-repository
    ${script}
    touch $out
  '';
  first-run = site: env: secrets-test site env ''
    secrets
    check-all-made
    for hash in secrets/oidc/*-hash.txt; do
      client=$(basename $hash -hash.txt)
      authelia crypto hash validate --password "$(decrypt oidc/$client-secret.age)" -- "$(cat $hash)" |
        grep -q 'password matches' || fail "$client's digest does not match its secret"
    done
    for public in secrets/keys/wg-*.pub; do
      node=$(basename $public .pub)
      [ "$(decrypt keys/$node.age | wg pubkey)" = "$(cat $public)" ] || fail "$node's public key does not match its private key"
    done

    git add secrets
    secrets | tee again
    grep -q 'nothing to do' again || fail "a second run was not a no-op"
    [ -z "$(git ls-files --modified --others secrets)" ] || fail "a second run changed something"
  '';
in {
  secrets-everything = first-run sites.everything { };
  # Listed explicitly, to catch sites asking for secrets they do not use
  secrets-small = first-run sites.shapes.lone-tailnet-relayed {
    used = [
      "credentials/mail-relay-password.age"
      "credentials/mail-relay-username.age"
      "keys/authelia-jwt.age"
      "keys/authelia-oidc-hmac.age"
      "keys/authelia-oidc-issuer.pem.age"
      "keys/authelia-session.age"
      "keys/authelia-storage.age"
      "keys/gatus-push.age"
      "keys/lldap-jwt.age"
      "keys/lldap-key-seed.age"
      "keys/status-alert-topic.age"
      "keys/valkey-ha.age"
      "keys/wg-alpha.age"
      "oidc/memos-secret.age"
      "passwords/lldap-admin-password.age"
    ];
  };
  secrets-failing = secrets-test sites.shapes.lone-bunny-hosted { } ''
    for generator in authelia openssl wg; do
      new-repository
      eval "$generator() { return 1; }; export -f $generator"
      ! secrets || fail "succeeded with $generator failing"
      unset -f $generator
      for secret in $(made); do
        [ -n "$(decrypt $secret)" ] || fail "$secret is empty after $generator failed"
      done
      secrets
      check-all-made
    done
  '';
  secrets-stale = secrets-test sites.shapes.lone-tailnet-relayed { } ''
    secrets
    ssh-keygen -q -t ed25519 -N "" -f other
    value=$(decrypt keys/wg-alpha.age)
    age -r "$(cat ${./key.pub})" -r "$(cat other.pub)" -o secrets/keys/wg-alpha.age <<< "$value"
    for args in "" --list; do
      secrets $args | tee output
      [ "$(grep -A 1 'encrypted to other keys' output | tail -n 1 | tr -d ' ')" = keys/wg-alpha.age ] || fail "'secrets $args' does not report it"
    done
    secrets agenix -r
    ! secrets --list | grep 'encrypted to other keys' || fail "still reported as stale after re-encrypting"
    [ "$(decrypt keys/wg-alpha.age)" = "$value" ] || fail "its value changed"
  '';
  installer-questions = pkgs.runCommand "installer-questions" { installer = ../site/install.sh; } ''
    bash ${./installer.sh}
    touch $out
  '';
  installer-image = pkgs.runCommand "installer-image" {
    nativeBuildInputs = with pkgs; [ git nix ];
    tool = sites.everything.apps.x86_64-linux.installer-image.program;
    NIX_REMOTE = "dummy://";
  } ''
    nix() { cp flake.nix "$TMPDIR"; echo "$CONF_REPO_URL" > "$TMPDIR/url"; mkdir -p result/iso; touch result/iso/a.iso; }
    export -f nix
    git init -q
    git remote add origin placeholder
    while read -r remote url; do
      git remote set-url origin $remote
      $tool image.iso
      [ "$(cat url)" = $url ] || { echo "FAILED: $remote became $(cat url)"; exit 1; }
    done <<END
    https://example.org/ada/site.git https://example.org/ada/site.git
    git@example.org:ada/site.git https://example.org/ada/site.git
    ssh://git@example.org/ada/site https://example.org/ada/site
    ssh://git@example.org:2222/ada/site https://example.org/ada/site
    END
    nix-instantiate --parse flake.nix > /dev/null
    touch $out
  '';
}
