# Scanner drop
# The Brother ADS-1700W scans into Paperless by SFTP: a second sshd, on the
# LAN only, that does nothing but accept uploads into
# /mnt/fast/paperless/scan-staging/. llm-ocr (stacks/paperless/compose.yaml)
# takes them from there into Paperless, upright and transcribed; the
# directory, its owner and its setgid bit are nixos/stack-dirs.nix's.
#
# A second daemon, not a Match block in the admin sshd: the scanner's firmware
# needs SHA-1 algorithms (ssh-rsa signatures, diffie-hellman-group14-sha1),
# and HostKeyAlgorithms / KexAlgorithms cannot be set per user. Here they cost
# little — one source address, one key, a chroot, upload only — and the admin
# sshd on :22 keeps OpenSSH's defaults.
#
# Who may connect, each enforced on its own:
#   - the firewall accepts :10103 only from allowFrom (the scanner);
#   - sshd accepts only `scanner@allowFrom`, by public key;
#   - the key line carries from="allowFrom",restrict.
# The key pair is the SCANNER's: its web UI generates it and exports the
# public half, which goes into ssh-pubkeys.nix as `scanner`. Null there means
# nobody gets in. The host key is a sops value (SCAN_SFTP_HOST_KEY), so a
# re-image keeps the key the scanner pinned; RSA because the firmware imports
# nothing else.
#
# Inside the chroot the account sees one directory, /inbox. Symlinks and hard
# links are refused: the reader on the other side would follow one to a file
# inside its own container.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib) mkOption types optionalString;

  cfg = config.bbs.scanSftp;
  sshPubkeys = import ../../ssh-pubkeys.nix;

  port = 10103;
  chroot = "/var/lib/scan-sftp";
  inbox = "/mnt/fast/paperless/scan-staging";
  hostKey = config.sops.secrets.SCAN_SFTP_HOST_KEY.path;

  # A copied file under /etc, never a store path: StrictModes refuses a key
  # file below a group-writable directory, and /nix/store is 1775.
  authorizedKeys = "/etc/scan-sftp/authorized_keys";

  sshdConfig = pkgs.writeText "scan-sftp-sshd_config" ''
    ListenAddress ${cfg.listenAddress}:${toString port}
    HostKey ${hostKey}
    PidFile none

    # The firmware's algorithms, added to OpenSSH's defaults rather than
    # replacing them.
    HostKeyAlgorithms +ssh-rsa
    PubkeyAcceptedAlgorithms +ssh-rsa
    KexAlgorithms +diffie-hellman-group14-sha1

    AllowUsers scanner@${cfg.allowFrom}
    AuthenticationMethods publickey
    AuthorizedKeysFile ${authorizedKeys}
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitRootLogin no
    # PAM for the account check only: with UsePAM no, sshd refuses the
    # password-locked system account even for a key.
    UsePAM yes
    StrictModes yes
    MaxAuthTries 3
    MaxSessions 2
    LoginGraceTime 30
    LogLevel VERBOSE

    ChrootDirectory ${chroot}
    ForceCommand internal-sftp -u 0002 -P symlink,hardlink
    Subsystem sftp internal-sftp
    AllowTcpForwarding no
    AllowStreamLocalForwarding no
    AllowAgentForwarding no
    X11Forwarding no
    PermitTunnel no
    PermitTTY no
    PermitUserRC no
  '';
in
{
  options.bbs.scanSftp = {
    allowFrom = mkOption {
      type = types.str;
      default = "10.0.0.4";
      description = ''
        The scanner's LAN address, the only source the firewall and sshd
        accept: an ISC DHCP static mapping on OPNsense, outside the pool.
      '';
    };
    listenAddress = mkOption {
      type = types.str;
      default = "10.0.0.3";
      description = "The VM's LAN address (network.nix); never the tailnet.";
    };
    authorizedKey = mkOption {
      type = types.nullOr types.str;
      default = sshPubkeys.scanner;
      description = "The scanner's public key; null grants nothing.";
    };
  };

  config = {
    sops.secrets.SCAN_SFTP_HOST_KEY = { };

    environment.etc."scan-sftp/authorized_keys" = {
      mode = "0444";
      text = optionalString (cfg.authorizedKey != null) ''
        from="${cfg.allowFrom}",restrict ${cfg.authorizedKey}
      '';
    };

    # gid 1000 is the paperless stack's uid/gid: the scanner's uploads land
    # group-owned by it (staging is setgid), so llm-ocr can take them.
    users.groups.paperless.gid = 1000;
    users.users.scanner = {
      isSystemUser = true;
      group = "paperless";
      description = "Document scanner (SFTP upload only)";
    };

    systemd.tmpfiles.rules = [
      # The chroot must be root-owned and writable by nobody else, all the
      # way up; inbox/ is only the bind-mount point.
      "d ${chroot} 0755 root root -"
      "d ${chroot}/inbox 0755 root root -"
    ];

    networking.firewall.extraCommands = ''
      iptables -A nixos-fw -p tcp -s ${cfg.allowFrom} --dport ${toString port} -j nixos-fw-accept
    '';

    systemd.services.scan-sftp = {
      description = "SFTP drop for the document scanner (Paperless consume)";
      # sops-nix writes the host key during activation, before any unit.
      after = [ "network.target" ];
      wantedBy = [ "multi-user.target" ];
      unitConfig.RequiresMountsFor = [ inbox ];
      restartTriggers = [
        sshdConfig
        config.environment.etc."scan-sftp/authorized_keys".text
      ];
      onFailure = [ "notify-failure@%n.service" ];
      serviceConfig = {
        # Skipped, never failed, while sopsgen has not minted the key yet.
        ExecCondition = "${pkgs.bash}/bin/bash -c '! ${pkgs.gnugrep}/bin/grep -q ^changeme ${hostKey}'";
        # The public half the scanner's "Server Public Key" import wants:
        #   ssh idan@10.0.0.3 cat /run/scan-sftp/host_key.pub
        ExecStartPre = "${pkgs.bash}/bin/bash -c '${pkgs.openssh}/bin/ssh-keygen -y -f ${hostKey} > /run/scan-sftp/host_key.pub'";
        ExecStart = "${pkgs.openssh}/bin/sshd -D -e -f ${sshdConfig}";
        RuntimeDirectory = "scan-sftp";
        RuntimeDirectoryMode = "0755";
        # `-`: a host without the stack's directories (the test VMs that do
        # not import stack-dirs.nix) still starts; the drop is just shut.
        BindPaths = [ "-${inbox}:${chroot}/inbox" ];
        Restart = "on-failure";
        RestartSec = 10;
      };
    };
  };
}
