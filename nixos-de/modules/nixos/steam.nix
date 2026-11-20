{ ... }:

# Steam ships its own FHS runtime, so native Linux games (RimWorld) and Proton
# need nothing else here; the module also turns on hardware.graphics.enable32Bit
# (already set in nvidia.nix) and adds steam-run for DRM-free Linux builds.
# Steam is an X11 client: under niri it draws through xwayland-satellite
# (modules/home/niri.nix).
{
  programs.steam.enable = true;
}
