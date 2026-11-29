#!/usr/bin/env bash
#
# Entry point for the test harness. See ./README.md.
#
#   ./tests/run.sh                # structural lints only — seconds, run this constantly (always green)
#   ./tests/run.sh deploy-check   # structural + deploy-readiness (sops-declared) + operator to-dos
#   ./tests/run.sh vps            # VPS: caddy + headscale + a real tailnet
#   ./tests/run.sh services       # services VM: sops -> komodo -> stacks
#   ./tests/run.sh tailnet        # both hosts on one tailnet, end to end
#   ./tests/run.sh authentik      # heavy: blueprint + OIDC secret contract
#   ./tests/run.sh paperless      # heavy: full stack, document pipeline
#   ./tests/run.sh backrest       # heavy: config seeding + the key gate
#   ./tests/run.sh rotation       # heavy: secret rotation restarts both consumers
#   ./tests/run.sh gitops         # komodo: push -> sync -> decrypt -> deploy -> update
#   ./tests/run.sh forwardauth    # heavy: the gate is on bentopdf, scoped to it (no login leg)
#   ./tests/run.sh forgejo        # heavy: healthz, admin seed, API repo, push/clone
#   ./tests/run.sh media          # heavy: gluetun kill-switch, codec ranking, EICAR + ffprobe chains
#   ./tests/run.sh immich         # heavy: config render, v3 API, thumbs sans ML, reboot
#   ./tests/run.sh books          # heavy: kavita/abs seeding, OPDS, :ro mounts, hook
#   ./tests/run.sh automation     # heavy: HA storage config, MQTT round trip, frigate
#   ./tests/run.sh tracking       # heavy: bookstack/homebox/karakeep headless seeding
#   ./tests/run.sh firefly        # heavy: remote_user_guard + the healthcheck lie
#   ./tests/run.sh dawarich       # heavy: the force_ssl/sidekiq interlock + seeded admin
#   ./tests/run.sh vaultwarden    # the ADMIN_TOKEN $-mangling regression + backup paths
#   ./tests/run.sh notes-sync     # heavy: rmfakecloud create-once window + the bare 22000 publish
#   ./tests/run.sh remarkable-notes # heavy: rm-notes against a real rmfakecloud — three lanes, the API move, the sandbox
#   ./tests/run.sh remarkable-lockdown # the tablet's firewall + units on x86: egress by gid, tailnet join, fail-closed
#   ./tests/run.sh util           # no-secrets stack, glance offline, the unhealthy-container alert
#   ./tests/run.sh windmill       # heavy: the seeded dependency cache + admin@windmill.dev retired
#   ./tests/run.sh restore        # the restore DRILL: dumps + a real restic repo round trip
#   ./tests/run.sh tandoor        # heavy: the silent SQLite fallback, proven absent
#   ./tests/run.sh wger           # heavy: admin/adminadmin retired + static files really served
#   ./tests/run.sh mealie         # heavy: changeme@example.com retired + sqlite by decision
#   ./tests/run.sh actual         # heavy: headless bootstrap + login contract
#   ./tests/run.sh wealthfolio    # heavy: argon2 $-quoting login round trip + boot-fatal OIDC pinned
#   ./tests/run.sh gatus          # the host-network bind, proven from another machine
#   ./tests/run.sh beszel         # heavy: the key/token triangle, and real disk numbers
#   ./tests/run.sh docspace       # heavy: the machine key in play is the one from sops
#   ./tests/run.sh journald-logging # the log driver + the `docker logs` contract
#   ./tests/run.sh silverbullet   # heavy: git-sync vs a real Forgejo — mirror, remote-wins, canary
#   ./tests/run.sh outline        # migrations, the local OIDC redirect leg, uid-1001 writes, backup
#   ./tests/run.sh victorialogs   # heavy: journald -> alloy -> VictoriaLogs ingest + retention flags
#   ./tests/run.sh ratio          # the ratio manager offline: media's env part, intake, autobrr filter
#   ./tests/run.sh proton         # bannered listeners sans creds + the calm no-login export loop
#   ./tests/run.sh excalidraw     # heavy: named-scene persistence through Postgres + the keyv/P3005 traps
#   ./tests/run.sh grist          # boot-fatal OIDC discovery against an issuer stub, formulas in gVisor, the doc dumps
#   ./tests/run.sh penpot         # heavy: the offline OIDC redirect contract, password login + registration refused
#   ./tests/run.sh disko          # disk-config.nix actually partitions
#   ./tests/run.sh proxmox        # image build gate (also part of all)
#   ./tests/run.sh remarkable2    # reMarkable bundle build gate: kernel + static userland (also part of all)
#   ./tests/run.sh proxmox-boot   # boots the image: cloud-init key -> sops decrypt
#   ./tests/run.sh stack <name>   # one stack, fast — for iterating on it
#   ./tests/run.sh all            # everything above
#   ./tests/run.sh debug vps      # interactive driver: a live VM and a REPL
#
set -euo pipefail
cd "$(dirname "$0")/.."

TARGET="${1:-lints}"

NIX_ARGS=()

case "$TARGET" in
  debug)
    SUITE="${2:?usage: run.sh debug <suite> — any suite target from the list above}"
    echo "==> Building interactive driver for '$SUITE'"
    nix-build tests "${NIX_ARGS[@]}" -A "driver.$SUITE" -o "result-driver-$SUITE"
    echo
    echo "    Starting the driver. Useful first commands:"
    echo "      start_all()"
    echo "      headscale_vps.shell_interact()   # or services_vm"
    echo "      print(headscale_vps.succeed('systemctl --failed'))"
    echo
    exec "./result-driver-$SUITE/bin/nixos-test-driver"
    ;;

  lints)
    # One check lives HERE and not in lints.nix: the nix derivations see a
    # copied source tree with no .git, so only this script can ask what is
    # TRACKED. Build artifacts have been committed five times across two
    # campaigns — a silent gap of exactly the shape the lint set exists to
    # close.
    if git rev-parse --git-dir >/dev/null 2>&1; then
      tracked_artifacts=$(git ls-files | grep -E '__pycache__|\.pyc$|\.tmp$|^result' || true)
      if [ -n "$tracked_artifacts" ]; then
        echo "FAIL tracked-artifacts: build artifacts are committed:" >&2
        echo "$tracked_artifacts" | sed 's/^/    /' >&2
        echo "  fix: git rm -r --cached <path>  (and check .gitignore covers it)" >&2
        exit 1
      fi
    fi
    exec nix-build tests "${NIX_ARGS[@]}" -A checks.lints --no-out-link
    ;;

  deploy-check)
    # A RED here does not mean the code is broken — it means the live host is
    # not yet ready to activate.
    echo "==> deploy-check: structural + deploy-readiness lints"
    nix-build tests "${NIX_ARGS[@]}" -A checks.deploy-check --no-out-link || rc=1
    echo
    echo "==> operator readiness (informational — not part of the exit code)"
    if git rev-parse --git-dir >/dev/null 2>&1; then
      root=$(git rev-parse --show-toplevel)
      # Real values are encrypted, so a decrypted changeme_ cannot leak here —
      # only committed placeholders match. sopsgen apply --dry-run lists which
      # REAL values are still placeholders (it needs no key for that).
      pending=$(git -C "$root" grep -lE 'changeme_' -- '**/secrets.example.env' 'headscale-vps/**/*.example' 2>/dev/null || true)
      [ -n "$pending" ] && { echo "  templates carrying changeme_ placeholders (fill the real files before deploy):"; echo "$pending" | sed 's/^/    /'; } || echo "  template placeholders: none flagged"
      nulls=$(git -C "$root" grep -n '= null' -- 'ssh-pubkeys.nix' 2>/dev/null || true)
      [ -n "$nulls" ] && { echo "  ssh-pubkeys.nix null entries (generate keypairs before deploy):"; echo "$nulls" | sed 's/^/    /'; } || echo "  ssh-pubkeys null entries: none"
      # An exemption a lint accepts but nobody has actually ruled on — today
      # auth-coverage-required's unauthenticated vhosts. Green build, open
      # question: exactly what this scan is for. The em dash is the marker (an
      # entry always reads "TODO: decide — <why it is still open>"), so prose
      # ABOUT the convention does not report itself; this file is excluded for
      # the same reason.
      undecided=$(git -C "$root" grep -n 'TODO: decide —' -- ':!tests/run.sh' 2>/dev/null || true)
      [ -n "$undecided" ] && { echo "  exemptions still marked TODO: decide (rule on these before opening the tailnet up):"; echo "$undecided" | sed 's/^/    /'; } || echo "  TODO: decide exemptions: none"
    fi
    exit "${rc:-0}"
    ;;

  stack)
    NAME="${2:?usage: run.sh stack <name>   (see stackChecks in tests/default.nix)}"
    exec nix-build tests "${NIX_ARGS[@]}" -A "stackChecks.$NAME" --no-out-link
    ;;

  disko)
    exec nix-build tests "${NIX_ARGS[@]}" -A diskoTest --no-out-link
    ;;

  proxmox-boot)
    exec nix-build tests "${NIX_ARGS[@]}" -A proxmoxBoot --no-out-link
    ;;

  # Keep this arm one line starting with `vps |` — run-sh-suite-parity reads it.
  vps | services | tailnet | authentik | paperless | backrest | rotation | gitops | forwardauth | forgejo | media | immich | books | automation | tracking | firefly | dawarich | vaultwarden | notes-sync | remarkable-notes | remarkable-lockdown | util | windmill | restore | tandoor | wger | mealie | actual | wealthfolio | gatus | docspace | beszel | journald-logging | silverbullet | outline | victorialogs | ratio | proton | excalidraw | grist | penpot)
    exec nix-build tests "${NIX_ARGS[@]}" -A "checks.$TARGET" --no-out-link
    ;;

  proxmox)
    # A flake build, not a tests attr: the image recipe lives in the root flake.
    exec nix build .#proxmox-image --no-link --print-build-logs
    ;;

  remarkable2)
    # Likewise a flake build: the armv7 kernel (kernel-required.txt checked at
    # configure time) and the static userland.
    exec nix build .#remarkable2-bundle --no-link --print-build-logs
    ;;

  all)
    nix-build tests "${NIX_ARGS[@]}" -A all --no-out-link
    # The image and bundle build gates ride along: "all" should mean all.
    nix build .#remarkable2-bundle --no-link --print-build-logs
    exec nix build .#proxmox-image --no-link --print-build-logs
    ;;

  *)
    echo "unknown target: $TARGET" >&2
    # Print the usage block above: everything from line 3 down to the first
    # non-comment line, so a new target never silently falls off the help.
    sed -n '3,/^set /p' "$0" | sed '$d' >&2
    exit 1
    ;;
esac
