# A site within a tailnet, with an app shared as a machine of its own. Headscale stands in for Tailscale,
# but has neither Services nor certificates
{ lib, pkgs, sites }:

let
  domain = "tail1234.ts.net";
  certificate = pkgs.runCommand "tailnet-certificate" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -noenc -keyout $out/key.pem -out request -subj /CN=tailnet
    openssl x509 -req -in request -CA ${../outside/ca.crt} -CAkey ${../outside/ca.key} -days 36500 -out $out/cert.pem \
      -extfile <(echo subjectAltName=DNS:files.${domain},DNS:auth.${domain})
    cp $out/cert.pem $out/certificate-alone.pem
    cat $out/key.pem >> $out/cert.pem
  '';
in {
  sites.shared = sites.lone (by-name: with by-name; [
    authelia lldap sftpgo { services.tailscale.serve.enable = lib.mkForce false; }
  ]) { inherit domain; dns.provider = "tailscale"; tailnet.shared-apps = [ "sftpgo" ]; };
  internet = {
    services.headscale = {
      enable = true;
      port = 8085;
      settings = {
        server_url = "https://controlplane.tailscale.com";
        dns = { base_domain = domain; override_local_dns = false; };
        derp = {
          urls = [ ];
          server = { enabled = true; region_id = 999; stun_listen_addr = "0.0.0.0:3478"; };
        };
      };
    };
    services.caddy.virtualHosts."controlplane.tailscale.com".extraConfig = ''
      tls {
        issuer internal {
          ca everyone-else
        }
      }
      reverse_proxy localhost:8085
    '';
    services.tailscale = {
      enable = true;
      interfaceName = "userspace-networking";
      extraDaemonFlags = [ "--socks5-server=localhost:1055" ];
    };
  };
  script = ''
    tailnet = "--proxy socks5h://localhost:1055"

    def join_tailnet(name, link):
        outside.succeed(f"headscale auth register --user {name} --auth-id {link.rsplit('/', 1)[1]}")

    outside.wait_for_unit("headscale.service")
    outside.succeed("headscale users create ada")
    # An earlier layout, with the key in a file of its own
    alpha.copy_from_host("${certificate}/certificate-alone.pem", "/var/lib/tailnet-certs/files/cert.pem")
    activate("shared", "alpha")

    with subtest("The host's machines join the tailnet"):
        alpha.succeed("systemd-run --unit=login --setenv=PATH=$PATH tailnet-login")
        for joined in range(2):
            links = until("a sign-in link", lambda: (found := re.findall(r"https://\S+/register/\S+", alpha.succeed("journalctl -u login -o cat")))[joined:] and found)
            join_tailnet("ada", links[joined])
        alpha.wait_until_succeeds("journalctl -u login | grep -i 'finished\\|deactivated'", timeout=30)
        assert "already in the tailnet" in alpha.succeed("tailnet-login")

    with subtest("Caddy loads a machine's new certificate"):
        alpha.copy_from_host("${certificate}/cert.pem", "/tmp/cert.pem")
        for name in ["auth", "files"]:
            alpha.succeed(f"cat /tmp/cert.pem > /var/lib/tailnet-certs/{name}/key-and-cert.pem")
        healthy()

    with subtest("A shared app and its sign-in are reachable from the tailnet"):
        outside.succeed("systemd-run --unit=join tailscale up --hostname=visitor")
        link = until("a sign-in link", lambda: re.search(r"https://\S+/register/\S+", outside.succeed("journalctl -u join -o cat")))
        join_tailnet("ada", link[0])
        outside.wait_until_succeeds(f"curl -sSf -m 10 {tailnet} https://files.${domain}/healthz", timeout=60)
        assert visit("https://auth.${domain}/api/health", options=tailnet)[0] == 200
        assert visit("http://files.${domain}/healthz", options=tailnet)[:2] == (200, "https://files.${domain}/healthz")

    with subtest("Apps see each visitor's own address"):
        address = outside.succeed("tailscale ip -4").strip()
        assert address in alpha.succeed("tail -n 5 /var/log/caddy/access-files.${domain}.log")

    with subtest("A shared machine only gives access to its own app"):
        port = systems["shared"]["status-port"]
        assert as_unit("alpha", "gatus-aggregator-report", f"curl -s http://127.0.0.1:{port}")[0] == 0
        for elsewhere in [f"http://files.${domain}:{port}", "http://files.${domain}:9091"]:
            outside.fail(f"curl -s -m 10 {tailnet} {elsewhere}")
        assert not visit("https://files.${domain}/", options=f"{tailnet} -H 'Host: users.${domain}'")[2]

    with subtest("The machines rejoin after a reboot"):
        reboot()
        outside.wait_until_succeeds(f"curl -sSf -m 10 {tailnet} https://files.${domain}/healthz", timeout=90)
  '';
}
