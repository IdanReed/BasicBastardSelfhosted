{ pkgs, inputs, ... }:

# Ollama on the RTX 4090: Paperless's LLM. The services VM reaches it at this
# host's tailnet address (PAPERLESS_AI_LLM_ENDPOINT in
# stacks/paperless/compose.yaml); while the desktop is off or asleep, Paperless
# holds each AI job and retries (stacks/paperless/ai-defer.sh).
#
# Tailnet only: it listens on every interface, but tailscale0 is the one
# trusted interface (tailscale.nix) and the LAN is default-deny with
# openFirewall left false. On the tailnet the headscale ACL lets only idan@'s
# own devices reach this host — Ollama has no auth of its own.
#
# The CUDA build is unfree, so cache.nixos.org does not carry it;
# cache.nixos-cuda.org does. A substituter added here is only in nix.conf AFTER
# the switch that adds it, so the first switch passes it by hand or compiles
# CUDA for hours:
#   sudo nixos-rebuild switch --flake .#desktop \
#     --option extra-substituters https://cache.nixos-cuda.org \
#     --option extra-trusted-public-keys cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=
let
  # From `nixpkgs-fresh`, like the kernel (configuration.nix): the main lock's
  # Ollama 0.23 is refused by the gemma4 manifest ("requires a newer version
  # of Ollama"). Back to `pkgs.ollama-cuda` once `nfu` moves the lock past it.
  fresh = import inputs.nixpkgs-fresh {
    inherit (pkgs.stdenv.hostPlatform) system;
    config.allowUnfree = true;
  };
in
{
  services.ollama = {
    enable = true;
    package = fresh.ollama-cuda;
    host = "0.0.0.0";
    # Pulled by ollama-model-loader.service after each start. Change it here
    # and in PAPERLESS_AI_LLM_MODEL together.
    loadModels = [ "gemma4:12b" ];
    environmentVariables = {
      # A batch of scans pays the ~8 GB VRAM load once; the GPU is free again
      # ten minutes after the last one.
      OLLAMA_KEEP_ALIVE = "10m";
    };
  };

  nix.settings = {
    substituters = [ "https://cache.nixos-cuda.org" ];
    trusted-public-keys = [
      "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
    ];
  };
}
