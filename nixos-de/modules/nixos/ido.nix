# Ido from Claude Code — the OS half: the AI-assistant token for Ido's MCP
# server (modules/home/ido.nix reads it). Minted in Ido under Settings → API
# tokens and MCP → AI assistants; every task written with it is attributed to
# that assistant, and deleting the assistant there revokes it.
{ lib, ... }:

{
  # /run/secrets/ido/mcp-token, idan-only — the helpers are unprivileged.
  sops.secrets = lib.genAttrs [ "ido/mcp-token" ] (name: {
    key = name;
    owner = "idan";
    mode = "0400";
  });
}
