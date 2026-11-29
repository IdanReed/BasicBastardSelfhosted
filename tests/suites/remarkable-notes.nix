# reMarkable notes suite: the rm-notes host unit (nixos/modules/remarkable-
# notes.nix) against a real rmfakecloud, with notebooks uploaded through
# rmfakecloud's own API so its blob store is laid out by rmfakecloud itself.
#
# Genuinely under test:
#   - **The store reader matches rmfakecloud's real layout.** The unit tests
#     run against a hand-built tree; here the tree is rmfakecloud's, written by
#     its .rmdoc import, so a format assumption that is wrong fails here.
#   - **All three lanes, end to end.** Typed text (with checkboxes) to
#     remarkable/typed, handwriting to remarkable/handwritten with page SVGs,
#     and the import lane: archive written and hash-checked, inbox note, then
#     the document moved to the tablet's Archive/ by rmfakecloud's API — and
#     still present, because nothing here deletes.
#   - **Idempotence.** The run after the move writes nothing; the run after
#     that takes the unchanged-root shortcut.
#   - **Never the first login.** Before the admin exists the unit refuses to
#     log in at all (rmfakecloud's first login creates an admin).
#   - **The sandbox is real.** The process reports 1000:1000 with no
#     supplementary groups (idan's include docker), and the unit's IP policy
#     is loopback-only.
#   - **Syncthing shares the handwriting read-only.** notes-sync-init adds the
#     Send Only folder and the vault's ignore line, and a second run of the
#     init changes nothing.
#
# Documented gaps (a green run covers NONE of these):
#   - **The tablet.** The notebooks are synthetic v6 pages written by rmscene;
#     a firmware that writes something rmscene cannot read is only caught by
#     the per-page error the pipeline reports.
#   - **The human-edit guard and rename handling** run in the unit tests
#     (nixos/remarkable-notes/tests), not here: rmfakecloud's API cannot edit
#     a notebook's pages, so the VM cannot make the tablet change a note.
#   - **Handwriting recognition.** No engine ships yet.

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
    images."ddvk_rmfakecloud_0_0_31"
    images."syncthing_syncthing_2_1_3"
    images."python_3_13-alpine" # notes-sync-init
  ];

  seedSrv = pkgs.runCommand "srv-seed-remarkable-notes" { } ''
    mkdir -p $out/stacks/notes-sync
    cp -r ${../../stacks/notes-sync}/. $out/stacks/notes-sync/
    chmod -R u+w $out/stacks/notes-sync
    rm -f $out/stacks/notes-sync/.env $out/stacks/notes-sync/secrets.example.env
    ln -s /run/stack-env/notes-sync.env $out/stacks/notes-sync/.env
  '';

  # The same documents the unit tests' fixtures.py describes, as the .rmdoc
  # zips the tablet exports and rmfakecloud's web UI imports.
  rmdocs = pkgs.runCommand "remarkable-notes-suite-rmdocs" {
    nativeBuildInputs = [ (pkgs.python3.withPackages (ps: [ ps.rmscene ])) ];
  } "python3 ${../../nixos/remarkable-notes/tests/fixtures.py} $out";
in
pkgs.testers.runNixOSTest {
  name = "remarkable-notes";

  globalTimeout = 3600;

  nodes.services =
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
          diskMB = 12288;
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
      # The suite starts every run itself: a timer firing mid-assertion would
      # hold the run lock and make a started run a silent no-op.
      systemd.timers.remarkable-notes.wantedBy = lib.mkForce [ ];
      systemd.timers.remarkable-notes-stale.wantedBy = lib.mkForce [ ];

      virtualisation.cores = lib.mkForce 2;
      virtualisation.emptyDiskImages = [ 8192 ];
      virtualisation.fileSystems = {
        "/srv" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "mode=0755" ];
        };
        "/mnt" = {
          device = "/dev/vdb";
          fsType = "ext4";
          autoFormat = true;
        };
      };

      # The notes-sync set production declares (nixos/stack-dirs.nix); the
      # module under test adds its own beneath /mnt/fast/vault.
      systemd.tmpfiles.rules = [
        "d /srv/stacks 0755 1000 1000 -"
        "d /var/lib/sops-nix 0700 root root -"
        "d /mnt/fast 0755 root root -"
        "d /mnt/slow 0755 root root -"
        "d /mnt/fast/rmfakecloud 0755 1000 1000 -"
        "d /mnt/fast/rmfakecloud/data 0755 1000 1000 -"
        "d /mnt/fast/syncthing 0755 1000 1000 -"
        "d /mnt/fast/syncthing/config 0755 1000 1000 -"
        "d /mnt/fast/vault 0755 1000 1000 -"
      ];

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

  testScript = ''
    import json
    import shlex

    NS = "docker compose -f /srv/stacks/notes-sync/compose.yaml -p notes-sync"
    RM = "http://127.0.0.1:10200"
    ST = "http://127.0.0.1:10201"
    VAULT = "/mnt/fast/vault"
    ARCHIVE = "/mnt/fast/remarkable-archive"
    RMDOCS = "${rmdocs}"

    # Fixture values from tests/fixtures/stacks/notes-sync.sops.json.
    RM_ADMIN = "rmadmin@test.invalid"
    RM_PASS = "test_rmfakecloud_password_not_secret"
    ST_KEY = "test_syncthing_api_key_not_secret_00000000000000000000"

    TYPED = "11111111-1111-4111-8111-111111111111"
    SKETCH = "22222222-2222-4222-8222-222222222222"
    MEETING = "33333333-3333-4333-8333-333333333333"

    def diag(label):
        print("=== diagnostics: " + label + " ===")
        for cmd in [
            "docker ps -a",
            "docker logs rmfakecloud 2>&1 | tail -60",
            "docker logs notes_sync_init 2>&1 | tail -40",
            "journalctl -u remarkable-notes --no-pager -o cat | tail -80",
            "find /mnt/fast/vault /mnt/fast/remarkable-archive -maxdepth 4 2>&1 | head -80",
            "find /mnt/fast/rmfakecloud/data -maxdepth 4 2>&1 | head -40",
        ]:
            print("--- " + cmd)
            print(services_vm.execute(cmd)[1])

    def notes_run():
        """Start the unit (oneshot: returns when the run ends) and return
        that invocation's log only."""
        # A finished oneshot has no InvocationID left to filter on; a journal
        # cursor taken before the start marks where this run begins.
        cursor = services_vm.succeed(
            "journalctl -n 0 --show-cursor -q | sed -n 's/^-- cursor: //p'"
        ).strip()
        services_vm.succeed("systemctl start remarkable-notes")
        logs = f"journalctl -u remarkable-notes --after-cursor={shlex.quote(cursor)} -o cat --no-pager"
        # journald can lag the unit's exit; every run ends on a `done:` line.
        services_vm.wait_until_succeeds(f"{logs} | grep -q 'rm-notes: done:'", timeout=60)
        return services_vm.succeed(logs)

    def tree():
        return json.loads(services_vm.succeed("rm-notes tree --json"))

    def st(path):
        return json.loads(services_vm.succeed(
            f"curl -sf --max-time 30 -H {shlex.quote('X-API-Key: ' + ST_KEY)} "
            f"{shlex.quote(ST + path)}"
        ))

    def rm(method, path, *curl_args):
        """rmfakecloud's web API with the admin's bearer token."""
        return services_vm.succeed(
            f"curl -sf --max-time 60 -X {method} -H \"Authorization: Bearer $(cat /tmp/rmtoken)\" "
            + " ".join(curl_args) + f" {RM}{path}"
        )

    def rm_json(method, path, body):
        return json.loads(rm(method, path, "-H 'Content-Type: application/json'",
                             "-d " + shlex.quote(json.dumps(body))))

    start_all()
    services_vm.wait_for_unit("multi-user.target")
    services_vm.wait_until_succeeds("test -s /srv/stacks/notes-sync/.env", timeout=120)
    services_vm.wait_for_unit("load-test-images.service")

    with subtest("the secrets the unit reads are rendered for idan, not root"):
        for key in ["RMFAKECLOUD_ADMIN_EMAIL", "RMFAKECLOUD_ADMIN_PASSWORD"]:
            stat = services_vm.succeed(
                f"stat -L -c '%a %U' /run/secrets/remarkable-notes/{key}"
            ).strip()
            assert stat == "400 idan", f"{key} is {stat}"

    with subtest("before rmfakecloud has an account, the unit never logs in"):
        # rmfakecloud creates an admin from the FIRST login on an empty store.
        # The unit must refuse rather than be that login.
        # A calm no-op that never logs in: every other suite boots this unit
        # with rmfakecloud unprovisioned, and so does a fresh bring-up.
        services_vm.succeed("systemctl start remarkable-notes")
        services_vm.wait_until_succeeds(
            "journalctl -u remarkable-notes -o cat --no-pager | grep -q 'nothing here may create one'",
            timeout=60,
        )
        services_vm.succeed("test ! -e /mnt/fast/rmfakecloud/data/users || [ -z \"$(ls -A /mnt/fast/rmfakecloud/data/users)\" ]")

    with subtest("notes-sync comes up and its init adds the read-only folder"):
        try:
            services_vm.succeed(f"{NS} up -d")
            services_vm.succeed(f"{NS} up -d --wait --wait-timeout 900 rmfakecloud syncthing")
            services_vm.wait_until_succeeds(
                "docker inspect --format '{{.State.Status}}' notes_sync_init | grep -qx exited",
                timeout=600,
            )
        except Exception:
            diag("compose up failed")
            raise
        rc = services_vm.succeed("docker inspect --format '{{.State.ExitCode}}' notes_sync_init").strip()
        logs = services_vm.succeed("docker logs notes_sync_init 2>&1")
        assert rc == "0", logs
        assert "CHANGE: created syncthing folder 'remarkable-handwritten' (send only)" in logs, logs
        assert "CHANGE: syncthing ignores for 'vault'" in logs, logs

    with subtest("Syncthing shares the handwriting Send Only, and the vault skips it"):
        folders = {f["id"]: f for f in st("/rest/config/folders")}
        hw = folders["remarkable-handwritten"]
        assert hw["type"] == "sendonly", hw
        assert hw["path"] == "/var/syncthing/vault/remarkable/handwritten", hw
        assert "/remarkable/handwritten" in (st("/rest/db/ignores?folder=vault")["ignore"] or [])
        services_vm.wait_until_succeeds(
            f"curl -sf -H {shlex.quote('X-API-Key: ' + ST_KEY)} "
            f"'{ST}/rest/db/status?folder=remarkable-handwritten' | grep -q '\"state\"'",
            timeout=120,
        )
        status = st("/rest/db/status?folder=remarkable-handwritten")
        assert status.get("errors", 0) == 0 and status.get("state") != "error", status

    with subtest("a second notes-sync-init run changes nothing"):
        out = services_vm.succeed("docker start -a notes_sync_init 2>&1")
        assert "CHANGE:" not in out, out

    with subtest("an account but no tablet sync yet: a calm no-op"):
        out = notes_run()
        assert "no tablet has synced yet" in out, out
        services_vm.succeed("systemctl start remarkable-notes-stale")

    with subtest("notebooks arrive through rmfakecloud's own import"):
        services_vm.succeed(
            "curl -sf --max-time 30 -X POST -H 'Content-Type: application/json' "
            f"-d {shlex.quote(json.dumps({'email': RM_ADMIN, 'password': RM_PASS}))} "
            f"{RM}/ui/api/login > /tmp/rmtoken"
        )
        import_id = rm_json("POST", "/ui/api/folders", {"name": "Import", "parentId": ""})["ID"]
        for label in ["typed-list", "sketch", "to-import"]:
            rm("POST", "/ui/api/documents/upload", f"-F file=@{RMDOCS}/{label}.rmdoc", "-F parent=root")
        # Uploaded to the root, then moved: rmfakecloud 0.0.31's .rmdoc import
        # puts the target folder in its cached tree but stores the zip's own
        # .metadata blob, so the tablet (and rm-notes, which reads the same
        # blobs) would see the notebook at the root. The move rewrites the blob.
        rm("PUT", "/ui/api/documents", "-H 'Content-Type: application/json'",
           "-d " + shlex.quote(json.dumps({"documentId": MEETING, "name": "Meeting notes", "parentId": import_id})))
        docs = {d["id"]: d for d in tree()["documents"]}
        assert docs[TYPED]["lane"] == "mirror", docs
        assert docs[SKETCH]["lane"] == "mirror" and docs[SKETCH]["pages"] == 3, docs[SKETCH]
        assert docs[MEETING]["lane"] == "import" and docs[MEETING]["path"] == "Import", docs[MEETING]

    with subtest("one run lands all three lanes"):
        try:
            out = notes_run()
        except Exception:
            diag("first real run failed")
            raise
        assert "running as uid=1000 gid=1000 groups=[]" in out, out
        assert "ERROR" not in out, out

        typed = services_vm.succeed(f"cat {VAULT}/remarkable/typed/Groceries.md")
        assert "# Groceries" in typed and "- [ ] milk\n- [x] eggs" in typed, typed

        hand = services_vm.succeed(f"cat {VAULT}/remarkable/handwritten/Sketch.md")
        assert "## Page 1" in hand and "## Page 3" in hand and "## Page 2" not in hand, hand
        for n in ["01", "03"]:
            services_vm.succeed(f"grep -q '<svg' {VAULT}/remarkable/handwritten/Sketch.pages/page-{n}.svg")
        services_vm.succeed(f"test ! -e {VAULT}/remarkable/handwritten/Sketch.pages/page-02.svg")

        inbox = services_vm.succeed(f"cat '{VAULT}/inbox/Meeting notes.md'")
        assert 'status: "needs-transcript"' in inbox and "typed header" in inbox, inbox
        manifest = json.loads(services_vm.succeed(f"cat {ARCHIVE}/{MEETING}/*/manifest.json"))
        assert manifest["note"] == "inbox/Meeting notes.md", manifest
        services_vm.succeed(f"cd {ARCHIVE}/{MEETING}/* && ${pkgs.unzip}/bin/unzip -l document.rmdoc | grep -q '{MEETING}.metadata'")

        owners = services_vm.succeed(
            f"find {VAULT}/remarkable {VAULT}/inbox {ARCHIVE} -mindepth 1 -printf '%U:%G\\n' | sort -u"
        ).split()
        assert owners == ["1000:1000"], owners

    with subtest("the imported notebook moved to Archive/ and was not deleted"):
        docs = {d["id"]: d for d in tree()["documents"]}
        archive = [d for d in docs.values() if d["type"] == "folder" and d["name"] == "Archive"]
        assert len(archive) == 1 and archive[0]["parent"] == "", archive
        assert docs[MEETING]["parent"] == archive[0]["id"], docs[MEETING]
        assert docs[MEETING]["lane"] == "archived", docs[MEETING]

    with subtest("the next run writes nothing, and the one after takes the shortcut"):
        out = notes_run()
        assert "CHANGE:" not in out, out
        out = notes_run()
        assert "unchanged; nothing to do" in out, out

    with subtest("the unit's network is loopback only"):
        props = services_vm.succeed(
            "systemctl show remarkable-notes -p IPAddressDeny -p IPAddressAllow -p ProtectSystem"
        )
        assert "0.0.0.0/0" in props and "127.0.0.0/8" in props and "ProtectSystem=strict" in props, props

    with subtest("the staleness check passes on a fresh sync"):
        services_vm.succeed("systemctl start remarkable-notes-stale")
  '';
}
