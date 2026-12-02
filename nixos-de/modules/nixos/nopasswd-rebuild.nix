# TEMPORARY — remove this file and its import in flake.nix when the LLM
# migration is done. Lets `idan` run nixos-rebuild without a password, so an
# agent session can switch the desktop unattended. nixos-rebuild can build and
# activate anything, so this is passwordless root for idan while it exists.
# (The servers already allow passwordless sudo for wheel; home-manager needs
# none.)
_: {
  security.sudo.extraRules = [
    {
      users = [ "idan" ];
      commands = [
        {
          command = "/run/current-system/sw/bin/nixos-rebuild";
          options = [ "NOPASSWD" ];
        }
      ];
    }
  ];
}
