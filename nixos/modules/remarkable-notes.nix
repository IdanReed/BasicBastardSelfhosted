# reMarkable notebooks -> markdown: rm-notes (nixos/remarkable-notes/) reads
# rmfakecloud's blob store and writes the vault Syncthing shares.
#
#   tablet Import/...   -> /mnt/fast/vault/inbox/<name>.md, the original
#                          archived in /mnt/fast/remarkable-archive, then moved
#                          to the tablet's Archive/ folder
#   typed text          -> /mnt/fast/vault/remarkable/typed/<path>.md
#   handwriting         -> /mnt/fast/vault/remarkable/handwritten/<path>.md
#                          (+ page SVGs); Syncthing shares this tree Send Only
#
# A host unit, not a stack: it is file-in/file-out with no port, the sandbox
# below can confine it to loopback, and the suite exercises it in the same VM
# as rmfakecloud.
#
# Sandbox:
#   - runs as 1000:1000 (the uid rmfakecloud's tree and Syncthing use) with NO
#     supplementary groups — idan's own include docker, which is root
#   - rmfakecloud's data is read-only; the only write path into it is
#     rmfakecloud's API on 127.0.0.1:10200, for the import lane's moves
#   - IPAddressDeny=any: loopback is the whole network (rmfakecloud, ntfy). A
#     handwriting engine added later on another host needs its own
#     IPAddressAllow, deliberately
{
  config,
  lib,
  pkgs,
  ...
}:

let
  rmNotes = pkgs.callPackage ../remarkable-notes/package.nix { };

  data = "/mnt/fast/rmfakecloud/data";
  vault = "/mnt/fast/vault";
  archive = "/mnt/fast/remarkable-archive";
  state = "/var/lib/remarkable-notes";

  # The notes-sync stack's own values, rendered a second time for a reader
  # that is not root. Stored once, in stacks/notes-sync/secrets.sops.json.
  stackSecret = key: {
    sopsFile = config.bbs.stackEnv.sourceFor "notes-sync";
    format = "json";
    inherit key;
    owner = "idan";
    mode = "0400";
  };

  dropToUser = "${pkgs.util-linux}/bin/setpriv --reuid=1000 --regid=1000 --clear-groups --";

  sandbox = {
    Type = "oneshot";
    ProtectSystem = "strict";
    # Redundant under ProtectSystem=strict, and kept to say it out loud.
    ReadOnlyPaths = [ "-${data}" ];
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    # setpriv needs these two to become 1000:1000; the program it starts has
    # no capabilities at all.
    CapabilityBoundingSet = [
      "CAP_SETUID"
      "CAP_SETGID"
    ];
    IPAddressDeny = "any";
    IPAddressAllow = "localhost";
    RestrictAddressFamilies = [
      "AF_INET"
      "AF_INET6"
      "AF_UNIX"
    ];
    RestrictNamespaces = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    LockPersonality = true;
    ProtectClock = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    ProtectKernelTunables = true;
    ProtectControlGroups = true;
    SystemCallArchitectures = "native";
    SystemCallFilter = [ "@system-service" ];
    UMask = "0022";
  };

  environment = {
    RM_NOTES_DATA = data;
    RM_NOTES_VAULT = vault;
    RM_NOTES_ARCHIVE = archive;
    RM_NOTES_STATE = state;
    RM_NOTES_RMFC_URL = "http://127.0.0.1:10200";
    RM_NOTES_NTFY_URL = "http://127.0.0.1:10001/alerts";
    RM_NOTES_EMAIL_FILE = config.sops.secrets."remarkable-notes/RMFAKECLOUD_ADMIN_EMAIL".path;
    RM_NOTES_PASSWORD_FILE = config.sops.secrets."remarkable-notes/RMFAKECLOUD_ADMIN_PASSWORD".path;
  };
in
{
  sops.secrets."remarkable-notes/RMFAKECLOUD_ADMIN_EMAIL" = stackSecret "RMFAKECLOUD_ADMIN_EMAIL";
  sops.secrets."remarkable-notes/RMFAKECLOUD_ADMIN_PASSWORD" = stackSecret "RMFAKECLOUD_ADMIN_PASSWORD";

  # `sudo rm-notes tree`: every tablet document and the lane it lands in,
  # read-only. Runs go through the unit (`systemctl start remarkable-notes`),
  # never this wrapper, because the sandbox is part of the contract.
  environment.systemPackages = [
    (pkgs.writeShellScriptBin "rm-notes" ''
      set -eu
      if [ "''${1:-}" != tree ]; then
        echo "usage: sudo rm-notes tree [--json]   (runs: sudo systemctl start remarkable-notes)" >&2
        exit 2
      fi
      ${lib.concatStrings (lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg v}\n") environment)}
      exec ${dropToUser} ${lib.getExe rmNotes} "$@"
    '')
  ];

  systemd.tmpfiles.rules = [
    "d ${vault}/remarkable 0755 1000 1000 -"
    "d ${vault}/remarkable/typed 0755 1000 1000 -"
    # Its own Syncthing folder (Send Only, notes-sync-init): peers can read
    # it but nothing they change comes back.
    "d ${vault}/remarkable/handwritten 0755 1000 1000 -"
    "d ${vault}/inbox 0755 1000 1000 -"
    # Imported originals. Never pruned; inside the /mnt/fast backup set.
    "d ${archive} 0750 1000 1000 -"
    # Caches and alert stamps only: deleting it costs one no-op pass.
    "d ${state} 0700 1000 1000 -"
  ];

  systemd.services.remarkable-notes = {
    description = "reMarkable notebooks to markdown";
    after = [ "docker.service" ];
    onFailure = [ "notify-failure@%n.service" ];
    inherit environment;
    serviceConfig = sandbox // {
      ExecStart = "${dropToUser} ${lib.getExe rmNotes} run";
      ReadWritePaths = [
        "${vault}/remarkable"
        "${vault}/inbox"
        archive
        state
      ];
    };
  };

  systemd.timers.remarkable-notes = {
    description = "Timer for reMarkable notebooks to markdown";
    wantedBy = [ "timers.target" ];
    # An unchanged tablet costs one 64-byte read of rmfakecloud's root.
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "5min";
    };
  };

  # The tablet only syncs over the tailnet, and nothing else notices when it
  # stops: a lapsed node, a firmware update that wiped the lockdown, a dead
  # battery.
  systemd.services.remarkable-notes-stale = {
    description = "Alert when the reMarkable has not synced in 14 days";
    onFailure = [ "notify-failure@%n.service" ];
    inherit environment;
    serviceConfig = sandbox // {
      ExecStart = "${dropToUser} ${lib.getExe rmNotes} check-stale --days 14";
      ReadWritePaths = [ state ];
    };
  };

  systemd.timers.remarkable-notes-stale = {
    description = "Timer for the reMarkable staleness check";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 09:00:00";
      Persistent = true;
    };
  };
}
