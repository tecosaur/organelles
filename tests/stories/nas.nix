# A home NAS: one host with a data drive
{ sites, ... }:

let
  nas = modules: sites.lone (by-name: with by-name; [ data-mounts ../modules/drive.nix authelia lldap site-root sftpgo ] ++ modules by-name) { server.resolver = { local-domains = [ "lan" ]; serve-lan = true; }; };
in {
  every-push = true;
  internet = { pkgs, ... }: { environment.systemPackages = [ pkgs.dnsutils ]; };
  machine.imports = [ ../modules/drive.nix ];
  sites = {
    # simulates a reinstalled host
    mistaken = nas (_: [ ({ lib, ... }: { age.secrets.wg-alpha.file = lib.mkForce ./nas/another-hosts-key.age; }) ]);
    corrected = nas (_: [ ]);
    grown = nas (by-name: with by-name; [ lyrion speedtest syncthing transmission vaultwarden ]);
  };
  script = ''
    with subtest("A deploy with secrets the host cannot decrypt is refused"):
        before = alpha.succeed("readlink -f /run/current-system")
        said = activate("mistaken", "alpha", timeout=30, may_fail=True)
        assert "alpha cannot decrypt secrets/keys/wg-alpha.age." in said and "ssh-ed25519" in said, said
        assert alpha.succeed("readlink -f /run/current-system") == before

    # The deploy must succeed without DNS records or certificates
    provider_fails("error")
    activate("corrected", "alpha", timeout=120)
    provider_recovers()
    healthy()

    with subtest("Signing in to SFTPGo creates an account with its folders"):
        def open_files(name):
            sign_in(name)
            address = visit("https://files.example.org/web/client/oidclogin", name)[1]
            assert address.startswith("https://files.example.org/web/client/files"), address

        for name in ["ada", "bob"]:
            add_person(name, "sftpgo", display_name=f"{name.title()} Example")
            open_files(name)
        listed = lambda path: {entry["name"] for entry in json.loads(visit(f"https://files.example.org/web/client/dirs?path={path}", "ada")[2])}
        assert {"Shared", "Public", "Backed up"} <= listed("/")
        assert listed("/Backed%20up") == {"Ada Example"}
        alpha.succeed("echo hello | tee '/data/home/shared/Ada Example/note' '/data/home/ada/Backed up/Ada Example/note'")
        for path in ["/Public", "/Shared/Ada%20Example", "/Backed%20up/Ada%20Example"]:
            assert "note" in listed(path), path

    with subtest("Lookups are encrypted, and survive losing a provider or Unbound"):
        lookup = lambda name: alpha.execute(f"resolvectl query {name}")[0] == 0
        unencrypted = lambda: int(re.search(r"packets (\d+)", outside.succeed("nft list counter inet router lookups"))[1])
        outside.succeed("nft 'add table inet router; add counter inet router lookups; add chain inet router input { type filter hook input priority 0; }'")
        outside.succeed("nft 'add rule inet router input iifname eth1 meta l4proto { tcp, udp } th dport 53 counter name lookups'")
        outside.succeed("nft 'add rule inet router input ip daddr { 1.1.1.2, 1.0.0.2 } drop; add rule inet router input ip6 daddr { 2606:4700:4700::1112, 2606:4700:4700::1002 } drop'")
        until("lookups work without Cloudflare", lambda: lookup("one.example.net"), timeout=30)
        alpha.succeed("systemctl kill -s KILL unbound")
        until("lookups work after Unbound is killed", lambda: lookup("two.example.net"), timeout=30)
        assert unencrypted() == 0, "lookups went to the router"
        assert lookup("printer.lan") and unencrypted() > 0
        outside.succeed("nft delete table inet router")

    with subtest("Devices on the home network can look names up, and others cannot"):
        ask = lambda name, source, kind="": outside.succeed(f"dig @11.0.0.1 -b {source} {kind} +tries=1 +time=5 {name}")
        for kind in "+notcp", "+tcp":
            assert "11.1.1.1" in ask("device.example.net", "192.168.1.20", kind)
            assert "status: REFUSED" in ask("device.example.net", "11.0.0.10", kind)
        assert "status: REFUSED" in ask("unknown.lan", "192.168.1.20")

    alpha.succeed("echo kept > /data/home/marker")
    deploy("grown")
    reboot(crash=True)
    alpha.succeed("grep kept /data/home/marker")
  '';
}
