# reMarkable 2 lockdown — remarkable2/device/, run on an x86 stand-in.
#
# The tablet's firewall, units and wrappers are plain sh and systemd, so the
# SAME files run here against x86 builds of the same tools
# (remarkable2/userland.nix with plain nixpkgs). Four VMs on one vlan: a
# headscale VPS (embedded DERP, STUN, a policy with tag:remarkable), the
# services VM (a tailnet node with nginx on 443 and 8443), an "internet" web
# server, and the tablet. The tablet's Wi-Fi is eth1 and its USB link a dummy
# usb0, set by the env file exactly as on the device.
#
# Genuinely under test:
#   - the rendered ruleset loads, and its fingerprint check passes
#   - root reaches neither the internet nor the VPS: on Wi-Fi only sockets with
#     tailscaled's gid get out, and only to the VPS (TLS, STUN) or as WireGuard
#     from its fixed port; the drop counter rises
#   - the gid is the whole match (a root process that takes it gets out) — the
#     stated limit, pinned so it is not mistaken for more
#   - hosts.sh pins headscale and rmfakecloud with no DNS, idempotently
#   - bootstrap.sh's tailnet step: a single-use, tagged, 15-minute preauth key
#     from `headscale preauthkeys create` (no user: a tag-only key), parsed
#     with bootstrap's own sed, joins through `--auth-key=file:` and comes up
#     tagged with no --advertise-tags (which headscale refuses for such a key);
#     the file is gone afterwards and the key is spent
#   - over the tailnet: services:443 yes, services:8443 no; inbound SSH over
#     the tailnet only, nothing on Wi-Fi
#   - rm-proxy: a reMarkable cloud name resolves to 127.0.0.1 and lands on
#     rmfakecloud over the tailnet, with mkcerts.sh's certificate; a name the
#     certificate does not cover is refused
#   - fail-closed: a changed table and a deleted table each turn Wi-Fi off and
#     shut the driver gate; a good reload restores both; a ruleset nft rejects
#     fails the unit, runs OnFailure= and takes tailscaled down with it
#
# Documented gaps:
#   - anything armv7: the kernel, the static binaries, kexec, the bootloader —
#     the bundle build is the gate for those (`./tests/run.sh remarkable2`)
#   - boot ordering against the tablet's own units (udev loading brcmfmac
#     before the firewall, home.mount): Phase 0 facts, checked on the device
#   - rfkill (a virtio NIC has none) and module unload: the dummy module
#     stands in for the Wi-Fi driver at the gate
#   - xochitl, rmfakecloud itself (nginx answers /health in its place), and
#     the production policy.hujson (the policy here only owns the tag)

{
  pkgs,
  lib,
  ...
}:

let
  userland = pkgs.callPackage ../../remarkable2/userland.nix {
    binPkgs = pkgs;
    rmfakecloud-proxy = pkgs.callPackage ../../remarkable2/rmfakecloud-proxy.nix { };
  };

  # The device's unit files, unmodified.
  units = pkgs.runCommand "rm-lockdown-units" { } ''
    mkdir -p $out/lib/systemd/system
    cp ${../../remarkable2/device/systemd}/* $out/lib/systemd/system/
  '';

  # A test CA for headscale and "rmfakecloud". Not the proxy's: that one comes
  # from mkcerts.sh below, the same script bootstrap.sh runs.
  testCerts = pkgs.runCommand "rm-lockdown-test-certs" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir -p $out && cd $out
    openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 3650 \
      -subj "/CN=rm-lockdown test CA" -addext "basicConstraints=critical,CA:TRUE" 2>/dev/null
    for n in headscale.idanreed.com rmfakecloud.svc.idanreed.com; do
      openssl req -new -newkey rsa:2048 -nodes -keyout $n.key -out $n.csr -subj "/CN=$n" 2>/dev/null
      printf 'subjectAltName=DNS:%s\nbasicConstraints=CA:FALSE\nextendedKeyUsage=serverAuth\n' $n > ext
      openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out $n.crt -days 3650 -extfile ext 2>/dev/null
    done
  '';

  proxyCerts =
    pkgs.runCommand "rm-lockdown-proxy-certs"
      {
        nativeBuildInputs = [
          pkgs.openssl
          pkgs.bash
          pkgs.coreutils
        ];
      }
      ''
        mkdir $out
        bash ${../../remarkable2/mkcerts.sh} $out
        test ! -e $out/ca.key
      '';

  policy = pkgs.writeText "policy.hujson" ''
    {
      "tagOwners": { "tag:remarkable": ["test@"] },
      "acls": [ { "action": "accept", "src": ["*"], "dst": ["*:*"] } ],
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = "remarkable-lockdown";

  nodes = {
    vps = {
      services.headscale = {
        enable = true;
        port = 8080;
        settings = {
          server_url = "https://headscale.idanreed.com";
          prefixes = {
            v4 = "100.64.0.0/10";
            v6 = "fd7a:115c:a1e0::/48";
          };
          derp = {
            urls = [ ];
            server = {
              enabled = true;
              region_id = 999;
              region_code = "headscale";
              region_name = "Headscale Embedded DERP";
              stun_listen_addr = "0.0.0.0:3478";
            };
          };
          dns = {
            magic_dns = false;
            base_domain = "tailnet.test";
            override_local_dns = false;
          };
          policy = {
            mode = "file";
            path = policy;
          };
        };
      };
      services.nginx = {
        enable = true;
        virtualHosts."headscale.idanreed.com" = {
          onlySSL = true;
          sslCertificate = "${testCerts}/headscale.idanreed.com.crt";
          sslCertificateKey = "${testCerts}/headscale.idanreed.com.key";
          locations."/" = {
            proxyPass = "http://127.0.0.1:8080";
            proxyWebsockets = true;
          };
        };
      };
      networking.firewall.allowedTCPPorts = [ 443 ];
      networking.firewall.allowedUDPPorts = [ 3478 ];
      environment.systemPackages = [ pkgs.headscale ];
    };

    internet = {
      services.nginx = {
        enable = true;
        virtualHosts.default.locations."/".return = "200 internet";
      };
      networking.firewall.allowedTCPPorts = [ 80 ];
    };

    services =
      { nodes, ... }:
      {
        security.pki.certificateFiles = [ "${testCerts}/ca.crt" ];
        networking.hosts.${nodes.vps.networking.primaryIPAddress} = [ "headscale.idanreed.com" ];
        services.tailscale.enable = true;
        services.nginx = {
          enable = true;
          virtualHosts."rmfakecloud.svc.idanreed.com" = {
            onlySSL = true;
            sslCertificate = "${testCerts}/rmfakecloud.svc.idanreed.com.crt";
            sslCertificateKey = "${testCerts}/rmfakecloud.svc.idanreed.com.key";
            locations."/health".return = "200 rmfakecloud-ok";
          };
          virtualHosts.other = {
            listen = [
              {
                addr = "0.0.0.0";
                port = 8443;
              }
            ];
            locations."/".return = "200 other-port";
          };
        };
        # The tablet's filter is under test, not this one.
        networking.firewall.enable = false;
        environment.systemPackages = [ pkgs.netcat ];
      };

    tablet = {
      # The rm-lockdown table is the only filter, as on the device.
      networking.firewall.enable = false;
      boot.kernelModules = [
        "tun"
        "dummy"
      ];
      # usb0 stands in for the USB gadget link; it must exist for the
      # ruleset's iifname/oifname to mean anything.
      networking.localCommands = ''
        ip link add usb0 type dummy 2>/dev/null || true
        ip link set usb0 up
      '';
      # hosts.sh rewrites the file in place, as it does /etc/hosts on the tablet.
      environment.etc.hosts.mode = "0644";
      security.pki.certificateFiles = [
        "${testCerts}/ca.crt"
        "${proxyCerts}/ca.crt"
      ];
      systemd.packages = [ units ];
      systemd.tmpfiles.rules = [
        "L+ /opt/rm-lockdown - - - - ${userland}/opt/rm-lockdown"
        "d /home/root/.config/rm-lockdown 0700 root root -"
      ];
      services.openssh = {
        enable = true;
        ports = [
          22
          2222
        ];
        openFirewall = false;
      };
    };
  };

  testScript =
    { nodes, ... }:
    let
      vpsIp = nodes.vps.networking.primaryIPAddress;
      servicesIp = nodes.services.networking.primaryIPAddress;
      tabletIp = nodes.tablet.networking.primaryIPAddress;
    in
    ''
      import json
      import re

      B = "/opt/rm-lockdown/bin"
      ENV = "/home/root/.config/rm-lockdown/env"
      CURL = f"{B}/curl --cacert /etc/ssl/certs/ca-certificates.crt"

      def drops():
          out = tablet.succeed(f"{B}/nft list chain inet rm_lockdown output")
          m = re.search(r'counter packets (\d+) bytes \d+ drop comment "rm-lockdown: egress drop"', out)
          assert m, out
          return int(m.group(1))

      def wifi_up():
          return ",UP" in tablet.succeed("ip -o link show eth1")

      start_all()
      vps.wait_for_unit("headscale.service")
      vps.wait_for_unit("nginx.service")
      vps.wait_for_open_port(443)
      internet.wait_for_unit("nginx.service")
      services.wait_for_unit("tailscaled.service")
      services.wait_for_unit("nginx.service")
      tablet.wait_for_unit("multi-user.target")

      vps.succeed("headscale users create test")
      uid = json.loads(vps.succeed("headscale users list -o json"))[0]["id"]
      svc_key = json.loads(vps.succeed(f"headscale preauthkeys create -u {uid} --reusable -o json"))["key"]
      services.succeed(f"tailscale up --login-server=https://headscale.idanreed.com --auth-key={svc_key} --timeout=120s")
      svc_ts = services.wait_until_succeeds("tailscale ip -4").strip()

      with subtest("the firewall loads from the env and verifies"):
          tablet.succeed(
              f"umask 077 && printf '%s\\n' VPS_IPV4=${vpsIp} SERVICES_TAILNET_IP={svc_ts} "
              f"SERVICES_TCP_PORTS=443 WAN_IF=eth1 WIFI_MODULE= > {ENV}"
          )
          # Requires= pulls the firewall in first.
          tablet.succeed("systemctl start rm-lockdown-tailscaled.service")
          tablet.succeed("systemctl is-active rm-lockdown-firewall.service")
          tablet.succeed(f"{B}/firewall.sh check")
          assert wifi_up()

      with subtest("hosts.sh pins the names the lockdown needs, idempotently"):
          tablet.succeed(f"{B}/hosts.sh sync")
          tablet.succeed("grep -qx '${vpsIp} headscale.idanreed.com' /etc/hosts")
          tablet.succeed(f"grep -qx '{svc_ts} rmfakecloud.svc.idanreed.com' /etc/hosts")
          tablet.succeed("grep -qx '127.0.0.1 internal.cloud.remarkable.com' /etc/hosts")
          out = tablet.succeed(f"{B}/hosts.sh sync 2>&1")
          assert "CHANGE" not in out, out

      with subtest("root reaches neither the internet nor the VPS"):
          before = drops()
          tablet.fail(f"{CURL} -sS -m 5 http://internet/")
          tablet.fail(f"{CURL} -sS -m 5 -o /dev/null https://headscale.idanreed.com/")
          assert drops() > before, "the egress drop counter did not move"

      with subtest("the gid is the whole match (the stated limit)"):
          tablet.succeed(
              f"{B}/setpriv --regid=41641 --clear-groups -- {CURL} -sS -m 10 -o /dev/null https://headscale.idanreed.com/"
          )

      with subtest("a single-use tagged preauth key joins the tablet; the key file is gone"):
          # bootstrap.sh's exact command and parse.
          key = vps.succeed(
              "headscale preauthkeys create --tags tag:remarkable --expiration 15m --output json"
              " | sed -n 's/.*\"key\": *\"\\([^\"]*\\)\".*/\\1/p'"
          ).strip()
          assert key, "bootstrap.sh's sed found no key in headscale's JSON"
          tablet.succeed(f"umask 077 && printf %s {key} > /run/rm-lockdown/authkey")
          tablet.succeed(
              f"{B}/tailscale up --login-server=https://headscale.idanreed.com"
              " --auth-key=file:/run/rm-lockdown/authkey --hostname=remarkable"
              " --accept-dns=false --netfilter-mode=off --timeout=120s;"
              " rc=$?; rm -f /run/rm-lockdown/authkey; exit $rc"
          )
          tablet.fail("test -e /run/rm-lockdown/authkey")
          tablet_ts = tablet.succeed(f"{B}/tailscale ip -4").strip()
          names = ("name", "given_name", "givenName")
          node = [n for n in json.loads(vps.succeed("headscale nodes list -o json")) if "remarkable" in (n.get(k) for k in names)]
          assert node and "tag:remarkable" in json.dumps(node[0]), node
          keys = json.loads(vps.succeed("headscale preauthkeys list -o json"))
          tagged = [k for k in keys if "tag:remarkable" in json.dumps(k)]
          assert tagged and all(k.get("used") and not k.get("reusable") for k in tagged), tagged

      with subtest("over the tailnet: services:443 only"):
          tablet.wait_until_succeeds(f"{CURL} -fsS -m 10 https://rmfakecloud.svc.idanreed.com/health | grep -q rmfakecloud-ok")
          tablet.fail(f"{CURL} -sS -m 5 http://{svc_ts}:8443/")
          tablet.fail(f"{CURL} -sS -m 5 http://${servicesIp}:8443/")

      with subtest("inbound: SSH over the tailnet, nothing else, nothing on Wi-Fi"):
          services.succeed(f"nc -z -w 5 {tablet_ts} 22")
          services.fail(f"nc -z -w 5 {tablet_ts} 2222")
          services.fail("nc -z -w 5 ${tabletIp} 22")

      with subtest("a reMarkable cloud name lands on rmfakecloud through the proxy"):
          tablet.succeed(
              "install -d -m 700 /home/root/.config/rm-lockdown/proxy && "
              "install -m 600 ${proxyCerts}/ca.crt ${proxyCerts}/proxy.key ${proxyCerts}/proxy.bundle.crt "
              "/home/root/.config/rm-lockdown/proxy/"
          )
          tablet.succeed("systemctl start rm-lockdown-proxy.service")
          tablet.wait_for_open_port(443, "127.0.0.1")
          tablet.succeed(f"{CURL} -fsS -m 10 https://internal.cloud.remarkable.com/health | grep -q rmfakecloud-ok")
          tablet.fail(f"{CURL} -sS -m 5 --resolve evil.example.com:443:127.0.0.1 https://evil.example.com/health")

      with subtest("a changed table: Wi-Fi off, the driver gate shut"):
          tablet.succeed(f"{B}/nft insert rule inet rm_lockdown output accept")
          tablet.fail(f"{B}/firewall.sh check")
          tablet.fail(f"{B}/wifi-gate.sh dummy")
          tablet.fail("systemctl start rm-lockdown-verify.service")
          tablet.succeed("test -e /run/rm-lockdown/radio-off")
          assert not wifi_up()

      with subtest("a good reload restores Wi-Fi and opens the gate"):
          tablet.succeed("systemctl reload rm-lockdown-firewall.service")
          tablet.succeed(f"{B}/firewall.sh check")
          tablet.succeed(f"{B}/wifi-gate.sh dummy")
          assert wifi_up()
          tablet.fail("test -e /run/rm-lockdown/radio-off")
          tablet.wait_until_succeeds(f"{CURL} -fsS -m 10 https://rmfakecloud.svc.idanreed.com/health | grep -q rmfakecloud-ok")

      with subtest("a deleted table: Wi-Fi off"):
          tablet.succeed(f"{B}/nft delete table inet rm_lockdown")
          tablet.fail("systemctl start rm-lockdown-verify.service")
          assert not wifi_up()
          tablet.succeed("systemctl reload rm-lockdown-firewall.service")
          assert wifi_up()

      with subtest("fail-closed: a ruleset nft rejects fails the unit and keeps Wi-Fi off"):
          # The env parser passes it (digits); nft refuses the port range.
          tablet.succeed(f"sed -i 's/^SERVICES_TCP_PORTS=.*/SERVICES_TCP_PORTS=70000/' {ENV}")
          tablet.fail("systemctl restart rm-lockdown-firewall.service")
          tablet.succeed("systemctl is-failed rm-lockdown-firewall.service")
          tablet.succeed("test -e /run/rm-lockdown/radio-off")
          assert not wifi_up()
          tablet.wait_until_succeeds("journalctl -u rm-lockdown-radio-off.service | grep -q 'Wi-Fi forced off'")
          tablet.fail("systemctl is-active rm-lockdown-tailscaled.service")
    '';
}
