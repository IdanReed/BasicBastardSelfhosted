# Paperless heavy suite: the full document pipeline on the services VM.
#
# The light services-vm suite proves the boot chain (sops-nix render ->
# stack-env-publish -> docker network -> komodo) and the small stacks; this one boots the multi-GB
# Paperless stack for real and pushes a document through it. Genuinely under
# test:
#   - the sops-nix render of the stack env (root-only, 0400)
#   - the real compose file: five containers, the named redis volume, the
#     /mnt/fast bind mounts, and the compose-network DNS the services rely on
#     (paperless -> tika/gotenberg by service name)
#   - env_file threading END TO END: the fixture's admin credentials must
#     produce a Django superuser that can mint an API token — container
#     liveness alone would pass with an empty or unread .env
#   - the consumption pipeline: an uploaded document travels HTTP -> redis
#     queue -> celery worker -> postgres, and comes back out of the API
#   - loopback-only publishing, verified from another host
#   - the scan drop (nixos/modules/scan-sftp.nix): a `scanner` node uploads
#     over SFTP with the firmware's legacy algorithms forced (ssh-rsa,
#     diffie-hellman-group14-sha1) against the host key from the sops fixture,
#     and the file is consumed; a wrong key, a symlink and any other host are
#     refused
#   - llm-ocr: a scanned PDF made while the "desktop" is dark goes in as
#     `llm-ocr-pending` and is transcribed and named once it answers; one made
#     while it answers is uploaded turned upright (the stored original's
#     /Rotate) with the model's text, and named from it
#   - the AI path: ai-defer.sh patches the 3.x source (the healthcheck gate),
#     paperless-init seeds the workflow, and a `desktop` node plays the LLM —
#     refusing, then blackholing (both must DEFER the job, never fail it),
#     then answering a canned classification that lands on the document
#
# Not covered here (and covered elsewhere or not at all): Caddy routing to
# paperless.svc.idanreed.com (services-vm suite covers the routing table),
# OCR of real scans (the fixture document is plain text; tika/gotenberg are
# only proven reachable), the real scanner firmware and the real model (the
# canned reply only proves Paperless's side of the contract), and Komodo
# actually *managing* this stack — compose is driven directly so a scheduler
# quirk cannot mask a compose-file bug.
#
# hardware-configuration.nix is not imported: it mounts real partitions by
# partlabel. Only the /srv + sops tmpfiles rules are reproduced from it; the
# /mnt/fast/paperless/* roots below are suite-local (the real host lets docker
# create bind sources on first `up`, which works because the paperless
# entrypoint chowns per USERMAP_* and postgres chowns pgdata itself).

{
  pkgs,
  lib,
  images,
  profiles,
  sopsModule,
  ...
}:

let
  # What the desktop's llama-server would answer. Paperless's openai-like
  # backend POSTs /v1/chat/completions with one tool (its
  # DocumentClassifierSchema) and tool_choice "required", and reads the
  # answer as that tool's call arguments. Every request is appended to a log
  # the test reads.
  fakeLlm = pkgs.writeText "fake-llm.py" ''
    import json
    from http.server import BaseHTTPRequestHandler, HTTPServer

    SUGGESTION = {
        "title": "Scan drop AI fixture title",
        "tags": ["scan-fixture-tag"],
        "correspondents": ["Fixture Utility Co"],
        "document_types": ["Bill"],
        "dates": ["2026-10-14"],
    }
    TRANSCRIPTION = "LLM transcription fixture: P1 Induced Matching"
    orientation_calls = 0


    class Handler(BaseHTTPRequestHandler):
        def reply(self, obj):
            body = json.dumps(obj).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            self.reply({"object": "list", "data": [{"id": "gemma4-12b", "object": "model"}]})

        def do_POST(self):
            length = int(self.headers.get("Content-Length", 0))
            req = json.loads(self.rfile.read(length) or b"{}")
            with open("/tmp/fake-llm.jsonl", "a") as log:
                log.write(json.dumps({"path": self.path, "body": req}) + "\n")
            fmt = (req.get("response_format") or {}).get("json_schema", {})
            if not req.get("tools"):
                # llm-ocr: which way up (every page reads upside down once,
                # then upright), or the page's text.
                global orientation_calls
                if fmt.get("name") == "orientation":
                    orientation_calls += 1
                    content = json.dumps({"rotation": 180 if orientation_calls % 2 else 0})
                else:
                    content = TRANSCRIPTION
                self.reply({
                    "id": "chatcmpl-fixture", "object": "chat.completion",
                    "created": 0, "model": req.get("model"),
                    "choices": [{"index": 0, "finish_reason": "stop",
                                 "message": {"role": "assistant", "content": content}}],
                    "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
                })
                return
            tools = req.get("tools")
            self.reply({
                "id": "chatcmpl-fixture",
                "object": "chat.completion",
                "created": 0,
                "model": req.get("model"),
                "choices": [{
                    "index": 0,
                    "finish_reason": "tool_calls",
                    "message": {
                        "role": "assistant",
                        "content": None,
                        "tool_calls": [{
                            "id": "call_fixture",
                            "type": "function",
                            "function": {
                                "name": tools[0]["function"]["name"],
                                "arguments": json.dumps(SUGGESTION),
                            },
                        }],
                    },
                }],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            })


    HTTPServer(("0.0.0.0", 8012), Handler).serve_forever()
  '';

  # One scanned page as an image-only PDF, turned by argv[3] degrees
  # counter-clockwise (180 = fed upside down).
  makeScan = pkgs.writeText "make-scan.py" ''
    import sys
    from PIL import Image, ImageDraw, ImageFont

    text, out, turn = sys.argv[1], sys.argv[2], int(sys.argv[3])
    page = Image.new("RGB", (1275, 1650), "white")
    ImageDraw.Draw(page).text((100, 200), text, font=ImageFont.load_default(size=48), fill="black")
    page.rotate(turn, expand=True).save(out, "PDF", resolution=150)
  '';

  stackImages = [
    images."ghcr_io_paperless-ngx_paperless-ngx_3_5_1"
    images."python_3_13-alpine" # paperless-init
    images."postgres_17_9-alpine"
    images."redis_7_4-alpine"
    images."apache_tika_3_3_0_0"
    images."gotenberg_gotenberg_8_31"
    # Not under test here, but bootstrap-komodo is wantedBy multi-user.target
    # in nixos/configuration.nix and runs during boot; without its image it
    # crash-loops and pollutes every journal dump with red herrings.
    images."ghcr_io_moghtech_komodo-core_2_3_4"
    images."ghcr_io_moghtech_komodo-periphery_2_3_4"
    images."ghcr_io_ferretdb_ferretdb_2_7_0"
    images."ghcr_io_ferretdb_postgres-documentdb_17-0_107_0-ferretdb-2_7_0"
  ];

  # Seeds /srv the way the real host gets it: Komodo's clone on the live
  # machine, a store copy here. ONLY the paperless stack is seeded — the other
  # stacks are the light suite's job — plus /srv/komodo, because
  # bootstrap-komodo runs unconditionally at boot and `docker compose up`
  # against an absent compose file would leave a failed unit in the boot
  # chain.
  seedSrv = pkgs.runCommand "srv-seed-paperless" { } ''
    mkdir -p $out/komodo $out/stacks/paperless
    cp ${../../komodo/compose.yaml} $out/komodo/compose.yaml

    cp -r ${../../stacks/paperless}/. $out/stacks/paperless/
    chmod -R u+w $out/stacks/paperless
    # The working-tree cp -r can capture a developer's locally-decrypted
    # plaintext .env (gitignored on purpose) in the world-readable store.
    rm -f $out/stacks/paperless/.env
    rm -f $out/stacks/paperless/secrets.example.env
    ln -s /run/stack-env/paperless.env $out/stacks/paperless/.env
  '';
in
pkgs.testers.runNixOSTest {
  name = "paperless";

  # The explicit wait budgets below (migrations + OCR pipeline) can exceed the
  # driver's 3600s default, and a driver-level timeout kills the VMs without
  # running any except handler — paperless_diag would never print. Two hours
  # keeps the worst case inside the budget with the diagnostics reachable.
  globalTimeout = 7200;

  nodes = {
    services =
      { config, pkgs, nodes, ... }:
      {
        imports = [
          sopsModule
          ../../nixos/configuration.nix

          profiles.noBootloader
          profiles.noDhcp
          # No headscale in this suite; left on boot it would retry forever
          # against an unreachable login server and hold up multi-user.target.
          profiles.manualTailscaleAutoconnect
          (profiles.sopsFixture ../fixtures/services-vm.sops.yaml)
          # Paperless + postgres + tika + gotenberg need real headroom:
          # migrations, OCR toolchain startup and the JVM in tika all fight
          # for memory, and the images plus a docker volume live on disk —
          # twice over, since docker's containerd store keeps each image's
          # blobs beside its unpacked layers. The 3.x image alone is a 2.5 GB
          # tarball (it carries the AI stack), which 16 GB no longer fits.
          (profiles.sized {
            memoryMB = 7168;
            diskMB = 32768;
          })
          (profiles.loadImages {
            inherit pkgs;
            images = stackImages;
            beforeUnits = [ "bootstrap-komodo.service" ];
          })
          # Komodo runs here, Forgejo does not: the fleet-sync bootstrap would try
          # to clone (gitops.nix covers it), and forgejo.service has no image.
          {
            systemd.services.komodo-sync-bootstrap.wantedBy = lib.mkForce [ ];
            systemd.services.forgejo.wantedBy = lib.mkForce [ ];
          }
        ];

        # bootstrap-komodo.service `requires = srv.mount`; the tmpfs gives it
        # a genuine .mount unit.
        # /mnt/fast is where the compose file bind-mounts everything.
        # Coverage lost: nothing — the real partitions are just ext4 mounts.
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
          # Copied from nixos/hardware-configuration.nix, which cannot be
          # imported here because it mounts real partitions by partlabel.
          "d /srv/komodo 0755 root root -"
          "d /srv/stacks 0755 1000 1000 -"
          "d /var/lib/sops-nix 0700 root root -"
          # Bind-mount roots from stacks/paperless/compose.yaml. root-owned is
          # correct: the paperless entrypoint chowns its four dirs to
          # USERMAP_UID/GID and postgres takes ownership of pgdata itself.
          "d /mnt/fast/paperless 0755 root root -"
          "d /mnt/fast/paperless/data 0755 root root -"
          "d /mnt/fast/paperless/media 0755 root root -"
          "d /mnt/fast/paperless/consume 0755 root root -"
          "d /mnt/fast/paperless/export 0755 root root -"
          "d /mnt/fast/paperless/pgdata 0755 root root -"
        ]
        # llm-ocr's staging and state: uid 1000 with no chown, so the owner
        # and mode under test are the generated ones, not a copy.
        ++ lib.filter (
          r:
          lib.hasInfix "/mnt/fast/paperless/scan-staging " r
          || lib.hasInfix "/mnt/fast/paperless/llm-ocr " r
        ) (import ../../nixos/stack-dirs.nix).systemd.tmpfiles.rules;

        # Populate /srv before anything reads it.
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
            mkdir -p /srv/komodo /srv/stacks
            cp -r --no-preserve=mode ${seedSrv}/komodo/. /srv/komodo/
            cp -r --no-preserve=mode ${seedSrv}/stacks/. /srv/stacks/
            chown -R 1000:1000 /srv/stacks
          '';
        };

        environment.systemPackages = with pkgs; [ docker-compose ];

        # The scan drop, pointed at this network: the real defaults are the
        # VM's and the scanner's LAN addresses, and the real key is the one
        # the scanner exports.
        bbs.scanSftp = {
          listenAddress = config.networking.primaryIPAddress;
          allowFrom = nodes.scanner.networking.primaryIPAddress;
          authorizedKey = lib.removeSuffix "\n" (builtins.readFile ../keys/test-scanner-key.pub);
        };
      };

    # Plays the ADS-1700W: an SFTP client and nothing else.
    scanner =
      { pkgs, ... }:
      {
        environment.systemPackages = [
          pkgs.openssh
          (pkgs.python3.withPackages (p: [ p.pillow ]))
        ];
      };

    # Plays the desktop: llama-swap's port, with nothing behind it until the
    # test "wakes" it by starting fake-llm.
    desktop =
      { pkgs, ... }:
      {
        networking.firewall.allowedTCPPorts = [ 8012 ];
        systemd.services.fake-llm = {
          description = "Canned OpenAI-compatible /v1/chat/completions (test only)";
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${fakeLlm}";
        };
      };

    # Another host on the LAN, for the negative binding assertion. The
    # services VM trusts tailscale0 wholesale, so anything this node can reach
    # on a non-tailnet interface is reachable from the whole VLAN — and
    # Paperless holds every scanned document on the box.
    outsider = { };
  };

  testScript =
    { nodes, ... }:
    ''
    start_all()

    def paperless_diag(machine):
        # wait_until_succeeds' `timeout` counts retries, not seconds, and each
        # failed curl burns its own --max-time. Migrations legitimately take
        # minutes, so when a wait finally gives up the journal is the only
        # thing that distinguishes "slow" from "crash-looping".
        for label, cmd in [
            ("containers", "docker ps -a"),
            ("paperless logs", "docker logs paperless 2>&1 | tail -100"),
            ("db logs", "docker logs paperless_db 2>&1 | tail -20"),
            ("redis logs", "docker logs paperless_redis 2>&1 | tail -20"),
            ("init logs", "docker logs paperless_init 2>&1 | tail -20"),
            ("llm-ocr logs", "docker logs paperless_llm_ocr 2>&1 | tail -40"),
            ("scan-staging", "ls -la /mnt/fast/paperless/scan-staging /mnt/fast/paperless/llm-ocr"),
            ("scan-sftp", "journalctl -u scan-sftp --no-pager | tail -30"),
            ("AI lines", "docker logs paperless 2>&1 | grep -iE 'ai-defer|AI backend|apply_ai' | tail -30"),
            ("disk/mem", "df -h /var/lib/docker /mnt/fast; free -m"),
        ]:
            print(f"=== {label} ===")
            print(machine.execute(cmd)[1])

    # -----------------------------------------------------------------------
    # (a) Secret decryption
    # -----------------------------------------------------------------------
    with subtest("the paperless stack env rendered root-only (0400)"):
        # bootstrap-komodo Requires+After stack-env-publish, so komodo up
        # proves the env was published.
        services_vm.wait_for_unit("bootstrap-komodo.service")
        services_vm.succeed("test -s /srv/stacks/paperless/.env")
        mode = services_vm.succeed("stat -L -c '%a' /srv/stacks/paperless/.env").strip()
        assert mode == "400", f"/srv/stacks/paperless/.env is mode {mode}, expected 400"
        # The key the end-to-end auth check depends on. Checking it here means
        # a later token failure points at Paperless, not at decryption.
        services_vm.succeed(
            "grep -q '^PAPERLESS_ADMIN_PASSWORD=' /srv/stacks/paperless/.env"
        )

    # Images are loaded before bootstrap-komodo, which the compose run below
    # must not race — an `up` while `docker load` still runs pulls nothing
    # (offline) and fails confusingly.
    services_vm.wait_for_unit("load-test-images.service")
    services_vm.wait_for_unit("bootstrap-komodo.service")

    # -----------------------------------------------------------------------
    # (b) The stack comes up
    # -----------------------------------------------------------------------
    # On the real host Komodo brings this up from /srv/stacks. Driving compose
    # directly tests the compose file, the decrypted env and the volumes,
    # without depending on Komodo's scheduler.
    with subtest("docker compose brings up all five containers"):
        # The LLM is this suite's `desktop` node, not the real desktop's
        # tailnet address, and a deferred job retries every 15s, not 300s.
        services_vm.succeed(
            "sed -i "
            "-e 's|http://100.64.0.3:8012|http://${nodes.desktop.networking.primaryIPAddress}:8012|' "
            "-e 's|PAPERLESS_AI_DEFER_INTERVAL=300|PAPERLESS_AI_DEFER_INTERVAL=15|' "
            "/srv/stacks/paperless/compose.yaml"
        )
        services_vm.succeed(
            "grep -q 'PAPERLESS_AI_LLM_ENDPOINT=http://${nodes.desktop.networking.primaryIPAddress}:8012/v1' "
            "/srv/stacks/paperless/compose.yaml"
        )
        services_vm.succeed(
            "grep -q 'PAPERLESS_AI_DEFER_INTERVAL=15' /srv/stacks/paperless/compose.yaml"
        )
        try:
            # --wait blocks on the paperless healthcheck, so this single
            # command already covers "migrations completed" and "ai-defer
            # applied". paperless-init is NOT in the --wait set: compose's
            # --wait fails an in-scope oneshot that exits 0 with no dependent.
            services_vm.succeed(
                "docker compose -f /srv/stacks/paperless/compose.yaml "
                "-p paperless up -d --wait --wait-timeout 600 "
                "paperless db redis tika gotenberg llm-ocr",
                timeout=700,
            )
        except Exception:
            paperless_diag(services_vm)
            raise

        running = services_vm.succeed(
            "docker ps --filter status=running --format '{{.Names}}'"
        ).split()
        for name in ["paperless", "paperless_db", "paperless_redis",
                     "paperless_tika", "paperless_gotenberg", "paperless_llm_ocr"]:
            assert name in running, f"{name} is not running; running: {running!r}"

    # -----------------------------------------------------------------------
    # (c) Web UI answers
    # -----------------------------------------------------------------------
    with subtest("the web UI answers 200"):
        # -L: unauthenticated / redirects to the login page, which must 200.
        # Generous retries: even after the healthcheck passes, the first
        # request can hit a still-warming worker pool.
        try:
            services_vm.wait_until_succeeds(
                "curl -sfL --max-time 10 http://127.0.0.1:10100/ -o /dev/null",
                timeout=300,
            )
        except Exception:
            paperless_diag(services_vm)
            raise

    # -----------------------------------------------------------------------
    # (d) The fixture admin account works
    # -----------------------------------------------------------------------
    # This is the assertion that proves env_file threading end to end: the
    # credentials exist only in the encrypted fixture, so a token can be
    # minted only if sops -> .env -> compose env_file -> Django superuser
    # creation all happened. Five green containers prove none of that.
    with subtest("the admin user from the fixture env can authenticate"):
        try:
            token = services_vm.succeed(
                "curl -sf --max-time 15 -X POST "
                "-d 'username=admin' -d 'password=test_admin_password' "
                "http://127.0.0.1:10100/api/token/ | jq -r .token"
            ).strip()
            assert token and token != "null", f"no token returned: {token!r}"
            AUTH = f"-H 'Authorization: Token {token}'"

            services_vm.succeed(
                f"curl -sf --max-time 15 {AUTH} "
                "http://127.0.0.1:10100/api/documents/ -o /dev/null"
            )
        except Exception:
            paperless_diag(services_vm)
            raise

    # -----------------------------------------------------------------------
    # (e) The pipeline
    # -----------------------------------------------------------------------
    # Upload -> redis queue -> celery worker -> postgres -> API. A dead worker
    # or a broken PAPERLESS_REDIS URL passes every assertion above and fails
    # only here.
    with subtest("an uploaded document comes out of the API"):
        services_vm.succeed(
            "printf 'paperless suite pipeline fixture: hello from the tests' "
            "> /tmp/pipeline-test.txt"
        )
        services_vm.succeed(
            f"curl -sf --max-time 60 {AUTH} "
            "-F document=@/tmp/pipeline-test.txt "
            "http://127.0.0.1:10100/api/documents/post_document/"
        )
        # Consumption parses, indexes and stores; minutes on first run while
        # NLTK data and classifiers warm up.
        try:
            services_vm.wait_until_succeeds(
                f"curl -sf --max-time 10 {AUTH} "
                "http://127.0.0.1:10100/api/documents/ "
                "| jq -e '.count == 1'",
                timeout=600,
            )
        except Exception:
            paperless_diag(services_vm)
            raise

    # -----------------------------------------------------------------------
    # (f) Cross-container DNS
    # -----------------------------------------------------------------------
    # tika and gotenberg publish no host ports at all — the only way paperless
    # can use them is by service name on the compose network, so reachability
    # is asserted from INSIDE the paperless container, not from the host.
    with subtest("tika and gotenberg are reachable from the paperless container"):
        try:
            services_vm.succeed(
                "docker exec paperless curl -sf --max-time 15 "
                "http://tika:9998/tika -o /dev/null"
            )
            services_vm.succeed(
                "docker exec paperless curl -sf --max-time 15 "
                "http://gotenberg:3000/health -o /dev/null"
            )
        except Exception:
            paperless_diag(services_vm)
            raise

    # -----------------------------------------------------------------------
    # (g) Loopback-only publishing
    # -----------------------------------------------------------------------
    with subtest("the web UI is not reachable from the VLAN"):
        # The compose file binds 127.0.0.1:10100 precisely so that Caddy is
        # the only path in; on 0.0.0.0 every document is one hop from the
        # whole tailnet. Verified from another host, not by reading the file.
        outsider.fail(
            "curl -sf --max-time 5 http://services-vm:10100/ -o /dev/null"
        )

    import json

    PAPERLESS = "docker compose -f /srv/stacks/paperless/compose.yaml -p paperless"
    # Every line Paperless logs, wherever this version sends a logger. Matched
    # with `grep >/dev/null`, never `grep -q`: -q exits at the first match and
    # the producer dies of SIGPIPE, which pipefail reports as a failure.
    LOGS = "{ docker logs paperless 2>&1; cat /mnt/fast/paperless/data/log/*.log 2>/dev/null; }"

    def ai_deferrals():
        return int(services_vm.succeed(
            LOGS + " | grep -c 'AI backend unreachable, retrying document' || true"
        ).strip() or "0")

    def doc_named(name):
        docs = json.loads(services_vm.succeed(
            f"curl -sf --max-time 15 {AUTH} "
            "'http://127.0.0.1:10100/api/documents/?page_size=100'"
        ))["results"]
        return next((d for d in docs if d["original_file_name"] == name), None)

    def scan_doc():
        return doc_named("scan-fixture.txt")

    def tag_id(name):
        tags = json.loads(services_vm.succeed(
            f"curl -sf --max-time 15 {AUTH} 'http://127.0.0.1:10100/api/tags/?page_size=100'"
        ))["results"]
        return next(t["id"] for t in tags if t["name"] == name)

    # -----------------------------------------------------------------------
    # (h) ai-defer and the seeded workflow
    # -----------------------------------------------------------------------
    with subtest("ai-defer patched the source and paperless-init seeds the workflow"):
        services_vm.succeed("docker logs paperless 2>&1 | grep 'ai-defer: CHANGE: patched' >/dev/null")
        try:
            services_vm.succeed(PAPERLESS + " up -d paperless-init")
            services_vm.wait_until_succeeds(
                "docker logs paperless_init 2>&1 "
                "| grep 'paperless-init: CHANGE: created workflow' >/dev/null",
                timeout=180,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        workflows = json.loads(services_vm.succeed(
            f"curl -sf --max-time 15 {AUTH} http://127.0.0.1:10100/api/workflows/"
        ))["results"]
        assert [w["name"] for w in workflows] == ["AI: name and tag"], workflows
        action = workflows[0]["actions"][0]
        assert action["type"] == 8, action
        assert action["ai_create_missing"] and action["ai_overwrite_existing"], action
        triggers = {tr["type"]: tr for tr in workflows[0]["triggers"]}
        assert sorted(triggers) == [2, 5], triggers  # Document Added, Manual
        assert sorted(triggers[2]["sources"]) == [1, 2, 3, 4], triggers
        # Scans are named by llm-ocr after transcribing, never on arrival.
        llm_tags = sorted([tag_id("llm-ocr"), tag_id("llm-ocr-pending")])
        assert sorted(triggers[2]["filter_has_not_tags"]) == llm_tags, triggers

        # A second run finds it and leaves it alone.
        services_vm.succeed(PAPERLESS + " up -d paperless-init")
        services_vm.wait_until_succeeds(
            "docker logs paperless_init 2>&1 | grep 'present - no change' >/dev/null",
            timeout=180,
        )

    # -----------------------------------------------------------------------
    # (i) The scan drop
    # -----------------------------------------------------------------------
    SFTP = (
        "sftp -P 10103 -o BatchMode=yes "
        "-o UserKnownHostsFile=/root/known_hosts -o StrictHostKeyChecking=yes "
        # What the firmware may be limited to; each is off by default and
        # added back only on this daemon.
        "-o HostKeyAlgorithms=ssh-rsa -o PubkeyAcceptedAlgorithms=ssh-rsa "
        "-o KexAlgorithms=diffie-hellman-group14-sha1 "
    )

    with subtest("the scanner uploads over SFTP and Paperless consumes it"):
        services_vm.wait_for_unit("scan-sftp.service")
        services_vm.wait_for_open_port(10103, "${nodes.services.networking.primaryIPAddress}")
        scanner.succeed("install -m 0600 ${../keys/test-scanner-key} /root/scan-key")
        # Pinned to the fixture's host key: proves sops -> /run/secrets -> sshd.
        scanner.succeed(
            "echo \"[services-vm]:10103 $(cut -d' ' -f1,2 ${../keys/test-scan-sftp-host-key.pub})\" "
            "> /root/known_hosts"
        )
        scanner.succeed(
            "printf 'Scan drop fixture: utility bill, statement date 2026-10-14, "
            "amount due 87.42' > /tmp/scan-fixture.txt"
        )
        scanner.succeed(
            "echo 'put /tmp/scan-fixture.txt inbox/scan-fixture.txt' "
            f"| {SFTP} -i /root/scan-key -b - scanner@services-vm"
        )
        try:
            services_vm.wait_until_succeeds(
                f"curl -sf --max-time 10 {AUTH} "
                "http://127.0.0.1:10100/api/documents/ | jq -e '.count == 2'",
                timeout=600,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        # Taken means removed from the drop.
        services_vm.wait_until_succeeds(
            "test -z \"$(ls -A /mnt/fast/paperless/scan-staging)\"", timeout=120)

    with subtest("the scan drop refuses symlinks, other keys and other hosts"):
        scanner.fail(
            "echo 'symlink /etc/passwd inbox/link' "
            f"| {SFTP} -i /root/scan-key -b - scanner@services-vm"
        )
        scanner.succeed("install -m 0600 ${../keys/test-ssh-key} /root/wrong-key")
        scanner.fail(
            "echo 'ls' | " + SFTP + "-i /root/wrong-key -b - scanner@services-vm"
        )
        # The firewall drops it before sshd sees it.
        outsider.fail("timeout 10 bash -c '</dev/tcp/services-vm/10103'")

    # -----------------------------------------------------------------------
    # (j) The desktop is off: the AI job waits
    # -----------------------------------------------------------------------
    with subtest("the AI job defers while the desktop refuses, then while it is dark"):
        try:
            # Refused: the port is open but nothing listens.
            services_vm.wait_until_succeeds(
                LOGS + " | grep 'AI backend unreachable, retrying document' >/dev/null",
                timeout=300,
            )
            # Dark: a sleeping desktop's address answers nothing, so this is
            # the 5s connect timeout, which must defer too.
            desktop.succeed("iptables -I INPUT -p tcp --dport 8012 -j DROP")
            seen = ai_deferrals()
            services_vm.wait_until_succeeds(
                LOGS + " | test $(grep -c 'AI backend unreachable, retrying document') -gt " + str(seen + 1),
                timeout=300,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        services_vm.fail(LOGS + " | grep -E 'giving up on document|apply_ai_suggestions.*raised unexpected'")
        doc = scan_doc()
        assert doc["title"] == "scan-fixture", f"AI applied while the desktop was off: {doc}"

    with subtest("a scan made while the desktop is dark goes in as llm-ocr-pending"):
        scanner.succeed(
            "python3 ${makeScan} 'Handwritten fixture page' /tmp/handwritten-fixture.pdf 0"
        )
        scanner.succeed(
            "echo 'put /tmp/handwritten-fixture.pdf inbox/handwritten-fixture.pdf' "
            f"| {SFTP} -i /root/scan-key -b - scanner@services-vm"
        )
        try:
            # In Paperless now, not held back for the desktop.
            services_vm.wait_until_succeeds(
                f"curl -sf --max-time 10 {AUTH} "
                "'http://127.0.0.1:10100/api/documents/?page_size=100' "
                "| jq -e '.results[] | select(.original_file_name == \"handwritten-fixture.pdf\")'",
                timeout=600,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        doc = doc_named("handwritten-fixture.pdf")
        assert tag_id("llm-ocr-pending") in doc["tags"], doc
        # Not named on arrival: that waits for the transcription.
        assert doc["title"] == "handwritten-fixture", doc

    # -----------------------------------------------------------------------
    # (k) The desktop wakes: the suggestion lands
    # -----------------------------------------------------------------------
    with subtest("once the desktop answers, the AI suggestion lands on the document"):
        desktop.succeed("iptables -D INPUT -p tcp --dport 8012 -j DROP")
        desktop.succeed("systemctl start fake-llm.service")
        desktop.wait_for_open_port(8012)
        try:
            services_vm.wait_until_succeeds(
                f"curl -sf --max-time 10 {AUTH} "
                "'http://127.0.0.1:10100/api/documents/?page_size=100' "
                "| jq -e '.results[] | select(.original_file_name == \"scan-fixture.txt\") "
                "| .title == \"Scan drop AI fixture title\"'",
                timeout=300,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        doc = scan_doc()

        def names(kind):
            return {o["id"]: o["name"] for o in json.loads(services_vm.succeed(
                f"curl -sf --max-time 15 {AUTH} http://127.0.0.1:10100/api/{kind}/"
            ))["results"]}

        # Missing items are created: the library started with none.
        assert "scan-fixture-tag" in [names("tags")[i] for i in doc["tags"]], doc
        assert names("correspondents")[doc["correspondent"]] == "Fixture Utility Co", doc
        assert names("document_types")[doc["document_type"]] == "Bill", doc
        assert doc["created"].startswith("2026-10-14"), doc

        # The pending scan: transcribed, re-tagged, then named from the text.
        try:
            services_vm.wait_until_succeeds(
                f"curl -sf --max-time 10 {AUTH} "
                "'http://127.0.0.1:10100/api/documents/?page_size=100' "
                "| jq -e '.results[] | select(.original_file_name == \"handwritten-fixture.pdf\") "
                "| .title == \"Scan drop AI fixture title\"'",
                timeout=300,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        doc = doc_named("handwritten-fixture.pdf")
        assert doc["content"].startswith("LLM transcription fixture"), doc
        assert tag_id("llm-ocr") in doc["tags"] and tag_id("llm-ocr-pending") not in doc["tags"], doc
        # Paperless's side of the contract: the configured model, one tool
        # whose parameters are its schema, and that tool required. (Thinking
        # is off at the server: llm.nix's --reasoning-budget 0.)
        desktop.succeed(
            "${pkgs.jq}/bin/jq -s -e 'map(select(.path == \"/v1/chat/completions\" and .body.tools != null)) "
            "| length > 0 and all(.body.model == \"gemma4-12b\" "
            "and (.body.tools | length) == 1 "
            "and (.body.tools[0].function.parameters | type) == \"object\" "
            "and .body.tool_choice == \"required\")' "
            "/tmp/fake-llm.jsonl"
        )

    with subtest("a scan made while the desktop answers arrives upright, with the model's text"):
        # Fed upside down.
        scanner.succeed(
            "python3 ${makeScan} 'Upside down fixture page' /tmp/upside-down.pdf 180"
        )
        scanner.succeed(
            "echo 'put /tmp/upside-down.pdf inbox/upside-down.pdf' "
            f"| {SFTP} -i /root/scan-key -b - scanner@services-vm"
        )
        try:
            services_vm.wait_until_succeeds(
                f"curl -sf --max-time 10 {AUTH} "
                "'http://127.0.0.1:10100/api/documents/?page_size=100' "
                "| jq -e '.results[] | select(.original_file_name == \"upside-down.pdf\") "
                "| .title == \"Scan drop AI fixture title\"'",
                timeout=600,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        doc = doc_named("upside-down.pdf")
        assert doc["content"].startswith("LLM transcription fixture"), doc
        assert tag_id("llm-ocr") in doc["tags"], doc
        # The stored original carries the turn the model asked for.
        rotate = services_vm.succeed(
            f"curl -sf --max-time 30 {AUTH} "
            f"'http://127.0.0.1:10100/api/documents/{doc['id']}/download/?original=true' "
            "| docker exec -i paperless_llm_ocr python3 -c "
            "'import io, sys, pikepdf; "
            "print([int(p.obj.get(\"/Rotate\", 0)) for p in pikepdf.open(io.BytesIO(sys.stdin.buffer.read())).pages])'"
        ).strip()
        assert rotate == "[180]", f"stored original /Rotate: {rotate}"
        # llm-ocr's side of the contract: an image, an orientation schema,
        # greedy decoding with a token cap for the text.
        desktop.succeed(
            "${pkgs.jq}/bin/jq -s -e 'map(select(.body.tools == null)) "
            "| (map(select(.body.response_format.json_schema.name == \"orientation\")) | length) >= 4 "
            "and all(.body.messages[0].content[1].type == \"image_url\" and .body.temperature == 0) "
            "and (map(select(.body.response_format == null)) | all(.body.max_tokens == 3072))' "
            "/tmp/fake-llm.jsonl"
        )

    # -----------------------------------------------------------------------
    # (l) A restart re-runs ai-defer on a patched tree
    # -----------------------------------------------------------------------
    with subtest("a restart finds the patch in place and stays healthy"):
        services_vm.succeed("docker restart paperless")
        try:
            services_vm.wait_until_succeeds(
                "test \"$(docker inspect -f '{{.State.Health.Status}}' paperless)\" = healthy",
                timeout=600,
            )
        except Exception:
            paperless_diag(services_vm)
            raise
        services_vm.succeed("docker logs paperless 2>&1 | grep 'ai-defer: already patched - no change' >/dev/null")
  '';
}
