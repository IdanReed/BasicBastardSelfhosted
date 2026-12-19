# Idun from Claude Code — the OS half: the AI-assistant token for Idun's MCP
# server (modules/home/idun.nix reads it). Minted in Idun under Settings → API
# tokens and MCP → AI assistants; every task written with it is attributed to
# that assistant, and deleting the assistant there revokes it.
{ lib, ... }:

{
  # /run/secrets/idun/mcp-token, idan-only — the helpers are unprivileged.
  sops.secrets = lib.genAttrs [ "idun/mcp-token" ] (name: {
    key = name;
    owner = "idan";
    mode = "0400";
  });
}
