# The reMarkable 2 lockdown, as the root flake's remarkable2-* packages.
#
#   kernel    reMarkable's 5.4.70 kernel with TUN and nf_tables built in
#   userland  /opt/rm-lockdown: tailscale, nft, rmfakecloud-proxy, the scripts
#   bundle    both, as the one tarball install.sh / install-kernel.sh take
#
# Built from usertam/remarkable2's own nixpkgs lock — its static armv7l musl
# cross set — but NOT through its overlay. The overlay is applied with
# `.extend`, which reaches every bootstrap stage including the build platform,
# so no native package hits the binary cache and the whole native toolchain
# rebuilds from source (tzdata's date-dependent check then fails it). Only the
# kernel recipe is taken from that repo, called from the input, never copied:
# it carries no licence.
{
  pkgs,
  remarkable2,
  stamp,
}:

let
  remarkablePkgs =
    remarkable2.inputs.nixpkgs.legacyPackages.${pkgs.stdenv.hostPlatform.system}.pkgsCross.remarkable2.pkgsStatic;

  kernel = import ./kernel.nix {
    inherit (pkgs) lib;
    base = (remarkablePkgs.callPackage "${remarkable2}/pkgs/remarkable2-kernel/package.nix" { }).kernel;
  };

  proxy = remarkablePkgs.callPackage ./rmfakecloud-proxy.nix { };

  # Python is only iproute2's optional routel script, and a static armv7 Python
  # is a long cross build for nothing. tailscale takes iproute2 too (its
  # wrapper's PATH, which the userland does not even ship).
  iproute2 = remarkablePkgs.iproute2.override { python3 = null; };

  userland = pkgs.callPackage ./userland.nix {
    binPkgs = remarkablePkgs // {
      inherit iproute2;
      tailscale = remarkablePkgs.tailscale.override { inherit iproute2; };
    };
    rmfakecloud-proxy = proxy;
  };
in
{
  inherit kernel userland proxy;
  bundle = pkgs.callPackage ./bundle.nix { inherit kernel userland stamp; };
}
