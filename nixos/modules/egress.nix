# Outbound access per stack
# Every container's new connections to anything that is not a docker network
# (the internet, the LAN, the tailnet) walk its stack's policy, declared beside
# the stack in egress.nix:
#
#   { mode = "deny"; allow = [ { to = "100.64.0.1/32"; port = 443; why = "…"; } ]; }
#
#   deny   only the allow-list gets out; the rest is logged and rejected
#   audit  everything gets out and is logged — for finding what a stack needs
#   open   everything gets out — the stack's job is the internet
#
# While `enforce` is false, deny behaves as audit: the rules are live and log
# what they WOULD reject. nixos/egress-sync.py keeps the iptables rules in step
# with the running containers (one source IP per container, matched to its
# compose project), because containers on `homelab` alone reach the internet
# through that shared bridge and a per-bridge rule cannot tell their stacks
# apart. Host-networked services (caddy, gatus, beszel-agent, silverbullet) and
# the host itself bypass FORWARD and are not covered. Blocked containers still
# resolve names: docker's resolver runs on the host.
#
# Logs: kernel lines `egress-deny <stack>: …` / `egress-audit <stack>: …`, one
# per distinct source, destination and port per hour; VictoriaLogs has them.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  inherit (lib)
    filterAttrs
    mapAttrs
    mkOption
    optionalAttrs
    types
    ;

  cfg = config.bbs.egress;
  root = ../..;
  stacksDir = root + "/stacks";

  # Every stack with an egress.nix, plus the two the host runs itself.
  discovered =
    mapAttrs (name: _: import (stacksDir + "/${name}/egress.nix")) (
      filterAttrs (
        name: type: type == "directory" && builtins.pathExists (stacksDir + "/${name}/egress.nix")
      ) (builtins.readDir stacksDir)
    )
    // optionalAttrs (builtins.pathExists (root + "/komodo/egress.nix")) {
      komodo = import (root + "/komodo/egress.nix");
    }
    // optionalAttrs (builtins.pathExists (root + "/forgejo/egress.nix")) {
      forgejo = import (root + "/forgejo/egress.nix");
    };

  allowType = types.submodule {
    options = {
      to = mkOption {
        type = types.str;
        description = "Destination CIDR, e.g. 100.64.0.1/32.";
      };
      proto = mkOption {
        type = types.enum [
          "tcp"
          "udp"
          "all"
        ];
        default = "tcp";
      };
      port = mkOption {
        type = types.nullOr types.port;
        default = null;
      };
      why = mkOption {
        type = types.str;
        description = "What needs it — shown in review, not in the rules.";
      };
    };
  };

  modeType = types.enum [
    "deny"
    "audit"
    "open"
  ];

  stackType = types.submodule {
    options = {
      mode = mkOption { type = modeType; };
      allow = mkOption {
        type = types.listOf allowType;
        default = [ ];
      };
      why = mkOption {
        type = types.str;
        default = "";
        description = "Why the stack has this mode (required reading for open).";
      };
    };
  };

  policy = pkgs.writeText "egress-policy.json" (
    builtins.toJSON {
      inherit (cfg) enforce default;
      stacks = mapAttrs (_: s: {
        inherit (s) mode;
        allow = map (
          a:
          {
            inherit (a) to proto;
          }
          // optionalAttrs (a.port != null) { inherit (a) port; }
        ) s.allow;
      }) cfg.stacks;
    }
  );

  sync = pkgs.writers.writePython3Bin "egress-sync" {
    flakeIgnore = [
      "E501"
      "W503"
      "W504"
    ];
  } (builtins.readFile ../egress-sync.py);
in
{
  options.bbs.egress = {
    enforce = mkOption {
      type = types.bool;
      default = false;
      description = "Reject what deny stacks may not reach. False: log it only.";
    };
    default = mkOption {
      type = modeType;
      default = "deny";
      description = "Policy for a container with no compose project, or one not yet synced.";
    };
    stacks = mkOption {
      type = types.attrsOf stackType;
      default = { };
      description = "Per compose project; filled from each stack's egress.nix.";
    };
  };

  config = {
    bbs.egress.stacks = discovered;

    systemd.services.docker-egress = {
      description = "Per-stack outbound policy for containers (EGRESS chain)";
      after = [ "docker.service" ];
      bindsTo = [ "docker.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [
        config.virtualisation.docker.package
        config.networking.firewall.package
      ];
      # A policy change takes effect on the next switch.
      restartTriggers = [ policy ];
      onFailure = [ "notify-failure@%n.service" ];
      serviceConfig = {
        ExecStart = "${sync}/bin/egress-sync ${policy}";
        Restart = "always";
        RestartSec = 5;
      };
    };
  };
}
