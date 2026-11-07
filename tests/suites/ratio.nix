# Ratio suite — the ratio stack booted offline: the manager, autobrr and
# autobrr-init. Hand-written because autobrr-init is a restart:"no" one-shot
# (mk-stack-suite's all-containers-running check), and because the stack's
# contract is with another stack's env and network.
#
# Genuinely under test:
#   - **The cross-stack env.** Its secrets are media's, rendered by
#     stacks/media/env.ratio.nix into /run/stack-env/media.ratio.env (root
#     0400) — the file the compose reads, with every key the registry names.
#   - **The manager comes up healthy with every box unreachable** (offline),
#     serves its UI and API on loopback only, and starts its event log on
#     /mnt/slow as uid 1000.
#   - **The intake accepts autobrr and only autobrr**: a post from autobrr's
#     container is taken (an `announce` event), one from the host is refused.
#   - **autobrr-init declares its half and exits 0**, and the manager declares
#     the intake filter (webhook to ratio-manager) over autobrr's API.
#   - **Settings change only through forward auth** (403 without its
#     header), and validate: a bad document is refused, a good one is stored
#     with an audit row.
#
# Documented gaps:
#   - Every box. qBittorrent, TorrentLeech, Prowlarr and the seedboxes are not
#     here; the guard, the policy and the drivers are covered by the
#     manager's own tests and its local rig (github.com/IdanReed/ratio-manager,
#     dev/run.sh: three real qBittorrents and fakes for the rest).
#   - Forward auth (the VPS outpost) and IRC.

{
  pkgs,
  lib,
  images,
  profiles,
  sopsModule,
  ...
}:

let
  stackImages = [
    images."ghcr_io_idanreed_ratio-manager_0_1_2"
    images."ghcr_io_autobrr_autobrr_v1_89_0"
    images."python_3_13-alpine"
  ];

  seedSrv = pkgs.runCommand "srv-seed-ratio" { } ''
    mkdir -p $out/stacks/ratio
    cp -r ${../../stacks/ratio}/. $out/stacks/ratio/
    chmod -R u+w $out/stacks/ratio
    rm -f $out/stacks/ratio/.env
  '';
in
pkgs.testers.runNixOSTest {
  name = "ratio";

  globalTimeout = 2400;

  nodes = {
    services =
      { config, pkgs, ... }:
      {
        imports = [
          sopsModule
          ../../nixos/configuration.nix

          profiles.noBootloader
          profiles.noDhcp
          profiles.manualTailscaleAutoconnect
          (profiles.sopsFixture ../fixtures/services-vm.sops.yaml)
          (profiles.sized {
            memoryMB = 3072;
            diskMB = 8192;
          })
          (profiles.loadImages {
            inherit pkgs;
            images = stackImages;
            beforeUnits = [ "multi-user.target" ];
          })
        ];

        systemd.services.bootstrap-komodo.wantedBy = lib.mkForce [ ];
        systemd.services.komodo-sync-bootstrap.wantedBy = lib.mkForce [ ];
        systemd.services.forgejo.wantedBy = lib.mkForce [ ];

        virtualisation.fileSystems = {
          "/srv" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [ "mode=0755" ];
          };
          "/mnt/fast" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [ "mode=0755" ];
          };
          "/mnt/slow" = {
            device = "tmpfs";
            fsType = "tmpfs";
            options = [ "mode=0755" ];
          };
        };

        systemd.tmpfiles.rules = [
          "d /srv/stacks 0755 1000 1000 -"
          "d /var/lib/sops-nix 0700 root root -"
        ]
        ++ lib.filter (
          r: lib.hasInfix "/mnt/fast/ratio-manager " r || lib.hasInfix "/mnt/slow/ratio-manager " r || lib.hasInfix "/mnt/fast/autobrr " r
        ) (import ../../nixos/stack-dirs.nix).systemd.tmpfiles.rules;

        systemd.services.seed-srv = {
          description = "Seed /srv from the repo (test only)";
          after = [ "srv.mount" ];
          requires = [ "srv.mount" ];
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };
          script = ''
            mkdir -p /srv/stacks
            cp -r --no-preserve=mode ${seedSrv}/stacks/. /srv/stacks/
            chown -R 1000:1000 /srv/stacks
          '';
        };

        environment.systemPackages = with pkgs; [
          docker-compose
          jq
        ];
      };

    outsider = { };
  };

  testScript = ''
    import json

    RATIO = "docker compose -f /srv/stacks/ratio/compose.yaml -p ratio"
    BASE = "http://127.0.0.1:10060"

    start_all()

    services_vm.wait_for_unit("multi-user.target", timeout=600)
    services_vm.wait_for_unit("stack-env-publish.service")
    services_vm.wait_for_unit("docker-network-homelab.service")
    services_vm.wait_for_unit("load-test-images.service")

    with subtest("media's part for this stack rendered root-only, with every key"):
        services_vm.succeed("test -s /run/stack-env/media.ratio.env")
        mode = services_vm.succeed("stat -c '%a %U' /run/stack-env/media.ratio.env").strip()
        assert mode == "400 root", mode
        keys = services_vm.succeed("cut -d= -f1 /run/stack-env/media.ratio.env").split()
        for k in ["PROWLARR_API_KEY", "QBIT_WEBUI_USER", "QBIT_WEBUI_PASSWORD", "AUTOBRR_PASSWORD",
                  "TL_RSS_KEY", "SEEDIT4ME_USERNAME", "SEEDIT4ME_PASSWORD", "PULSED_USERNAME",
                  "PULSED_PASSWORD", "TL_NICKSERV_PASSWORD"]:
            assert k in keys, f"{k} missing from media.ratio.env: {keys}"

    with subtest("the stack comes up: manager and autobrr healthy, autobrr-init exits 0"):
        # media's network is the media stack's; here it only has to exist.
        services_vm.succeed("docker network create media_default")
        services_vm.succeed(f"{RATIO} up -d --wait --wait-timeout 300 ratio-manager autobrr")
        # autobrr-init is a restart:"no" one-shot and depends ON autobrr, so
        # naming the two long-running services above never creates it. It stays
        # out of the --wait set: --wait treats a container that exits as a
        # failure, and exiting 0 is this one's whole job.
        services_vm.succeed(f"{RATIO} up -d --no-deps autobrr-init")
        services_vm.wait_until_succeeds(
            "test \"$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}}' ratio_autobrr_init)\" = 'exited 0'",
            timeout=180,
        )

    with subtest("API and UI answer; every box is merely unreachable"):
        services_vm.succeed(f"curl -fsS {BASE}/healthz | jq -e '.ok == true and .halt == false'")
        services_vm.succeed(f"curl -fsS {BASE}/ | grep -q 'Ratio manager'")
        st = json.loads(services_vm.succeed(f"curl -fsS {BASE}/api/v1/state"))
        assert st["halt"] is None, st["halt"]
        assert st["dry_run"] is False

    with subtest("the event log starts on /mnt/slow, owned by the container's uid"):
        services_vm.wait_until_succeeds("ls /mnt/slow/ratio-manager/events/*.jsonl.zst", timeout=60)
        owner = services_vm.succeed("stat -c '%u' /mnt/slow/ratio-manager/events/*.jsonl.zst | head -1").strip()
        assert owner == "1000", owner
        services_vm.succeed("test -s /mnt/fast/ratio-manager/manager.db")

    with subtest("the intake takes autobrr's posts and refuses anyone else's"):
        body = '{"tl_id":"424242","name":"Test.Release.2026.1080p","category":"Movies :: HD","freeleech":false,"size":0}'
        code = services_vm.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Content-Type: application/json' -d '{body}' {BASE}/api/v1/intake/autobrr"
        ).strip()
        assert code == "403", f"the host's post was not refused: {code}"
        services_vm.succeed(
            f"docker exec autobrr curl -fsS -H 'Content-Type: application/json' -d '{body}' "
            "http://ratio-manager:8080/api/v1/intake/autobrr"
        )
        services_vm.wait_until_succeeds(
            f"curl -fsS '{BASE}/api/v1/events?kind=announce' | jq -e '.events | map(.data.tl_id) | index(\"424242\")'",
            timeout=30,
        )

    with subtest("the manager declares autobrr's intake filter"):
        services_vm.wait_until_succeeds(
            "docker logs ratio_manager 2>&1 | grep -q 'every announce to http://ratio-manager:8080/api/v1/intake/autobrr'",
            timeout=180,
        )

    with subtest("settings: only through forward auth; a bad document is refused, a good one stored and audited"):
        good = f"-d '{{\"settings\":{{\"scoring\":{{\"swap_margin\":2.0}}}}}}' {BASE}/api/v1/settings"
        code = services_vm.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT -H 'Content-Type: application/json' {good}"
        ).strip()
        assert code == "403", f"a settings change without forward auth was not refused: {code}"
        # Caddy's forward auth sets this header (and strips a client's); here
        # the test stands in for it.
        fwd = "-H 'X-Authentik-Username: test'"
        code = services_vm.succeed(
            f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT {fwd} -H 'Content-Type: application/json' "
            f"-d '{{\"settings\":{{\"policy\":{{\"home\":\"yolo\"}}}}}}' {BASE}/api/v1/settings"
        ).strip()
        assert code == "422", code
        services_vm.succeed(f"curl -fsS -X PUT {fwd} -H 'Content-Type: application/json' {good} | jq -e .ok")
        services_vm.succeed(f"curl -fsS {BASE}/api/v1/settings/audit | jq -e 'length >= 1'")

    with subtest("10060 answers on loopback and nowhere else"):
        ip = services_vm.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        outsider.succeed(f"ping -c1 -W5 {ip} >/dev/null")
        outsider.fail(f"curl -s --max-time 10 http://{ip}:10060/healthz >/dev/null")
  '';
}
