{ inputs, pkgs, ... }:

# Hourglass — countdown timer (`hourglass 5 minutes`, `hourglass until 2pm`).
# Settings live in ~/.config/hourglass/settings.json, which the app rewrites;
# set them from its right-click menu, not here. Opens floating: the window rule
# is in niri.nix.
#
# The package is the flake's own build, not the module default (which rebuilds
# against our `pkgs`): see the `hourglass` input in flake.nix.
{
  programs.hourglass = {
    enable = true;
    package = inputs.hourglass.packages.${pkgs.stdenv.hostPlatform.system}.hourglass;
  };
}
