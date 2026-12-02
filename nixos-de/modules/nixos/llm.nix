{ pkgs, inputs, ... }:

# Local LLM on the RTX 4090: llama-swap in front of llama.cpp's llama-server,
# one OpenAI-compatible endpoint for every consumer — Paperless (AI naming and
# tagging) and Finance (category suggestions, summaries, document extraction).
# The services VM reaches it at this host's tailnet address, port 8012.
#
# llama-swap starts llama-server on the first request and stops it `ttl`
# seconds after the last, so the GPU is free while nothing is asking. A request
# that arrives while the model loads waits for it (healthCheckTimeout).
#
# Why llama.cpp directly and not Ollama: the context size is a flag here, not a
# global default that silently truncates OpenAI-API requests; JSON schemas are
# enforced by grammar; new architectures land here first.
#
# Tailnet only: it listens on every interface, but tailscale0 is the one
# trusted interface (tailscale.nix) and the LAN is default-deny with
# openFirewall left false. On the tailnet the headscale ACL lets only idan@'s
# own devices reach this host — llama-server has no auth of its own.
#
# The CUDA build is unfree, so cache.nixos.org does not carry it;
# cache.nixos-cuda.org does. A substituter added here is only in nix.conf AFTER
# the switch that adds it, so the first switch passes it by hand or compiles
# CUDA for hours:
#   sudo nixos-rebuild switch --flake .#desktop \
#     --option extra-substituters https://cache.nixos-cuda.org \
#     --option extra-trusted-public-keys cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=
let
  # From `nixpkgs-fresh`: llama.cpp support for gemma4 postdates the main
  # lock. cudaSupport set globally (not `.override`) is the variant the CUDA
  # cache builds.
  fresh = import inputs.nixpkgs-fresh {
    inherit (pkgs.stdenv.hostPlatform) system;
    config = {
      allowUnfree = true;
      cudaSupport = true;
    };
  };

  # Weights pinned by repo commit and sha256 (Hugging Face's LFS oid). Q6_K is
  # near-lossless — what matters when the job is transcribing digits.
  hf =
    rev: file: sha256:
    pkgs.fetchurl {
      name = file;
      url = "https://huggingface.co/unsloth/gemma-4-12b-it-GGUF/resolve/${rev}/${file}";
      inherit sha256;
    };
  rev = "fc034cfff751157913579611efad8462ac1be606";
  gemma =
    hf rev "gemma-4-12b-it-Q6_K.gguf"
      "6f394336500bb5409bd68c31aa9d75097b5e6104f6cf30c82a09a7b64df41faf";
  # The vision projector, for scanned documents.
  gemmaVision =
    hf rev "mmproj-F16.gguf"
      "91f086971e56d7a7d8d39e271873fccdb49541bd259d6e02c401a4f1cb7a219e";
in
{
  services.llama-swap = {
    enable = true;
    package = fresh.llama-swap;
    listenAddress = "0.0.0.0";
    port = 8012;
    settings = {
      # First load reads ~10 GB from disk into VRAM.
      healthCheckTimeout = 300;
      models."gemma4-12b" = {
        # --ctx-size is explicit: a long statement plus its schema must never
        # be cut short. --reasoning-budget 0: gemma4 would otherwise think
        # before every answer, ~4x the tokens for the same JSON. --jinja (the
        # default, stated) gives the model's own chat template, which is what
        # makes tool calls work for Paperless.
        cmd = builtins.concatStringsSep " " [
          "${fresh.llama-cpp}/bin/llama-server"
          "--host 127.0.0.1 --port \${PORT}"
          "--model ${gemma} --mmproj ${gemmaVision}"
          "--n-gpu-layers 999 --flash-attn on"
          "--ctx-size 32768 --parallel 1"
          "--jinja --reasoning-budget 0"
          "--no-webui"
        ];
        # Unload ten minutes after the last request.
        ttl = 600;
        # Paperless was configured against Ollama's tag.
        aliases = [ "gemma4:12b" ];
      };
    };
  };

  nix.settings = {
    substituters = [ "https://cache.nixos-cuda.org" ];
    trusted-public-keys = [
      "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
    ];
  };
}
