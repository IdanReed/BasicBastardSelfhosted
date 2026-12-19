{ pkgs, ... }:

# Ido from Claude Code: its MCP server (/api/mcp) adds, schedules and moves
# tasks; `ido-api` covers what MCP can't — a position inside a section or a
# day (REST placement). The `ido-tasks` skill says which to use. Both read the
# token sops-nix renders (modules/nixos/ido.nix), so it never lands in
# ~/.claude.json or a transcript.
#
# Claude Code owns ~/.claude.json, so the server is registered once by hand,
# with the same URL as `url` below:
#   claude mcp add-json -s user ido '{"type":"http","url":"https://ido.svc.idanreed.com/api/mcp","headersHelper":"ido-mcp-headers"}'
# A headersHelper runs only in a workspace whose trust dialog was accepted.
let
  # The ido stack's Caddy vhost; it moves with the stack.
  url = "https://ido.svc.idanreed.com";
  tokenFile = "/run/secrets/ido/mcp-token";

  requireToken = ''
    if [ ! -r ${tokenFile} ]; then
      echo "ido: ${tokenFile} is missing. Add ido/mcp-token with" >&2
      echo "  sopsedit nixos-de/secrets.sops.yaml, then nrs." >&2
      exit 1
    fi
  '';

  # Claude Code's headersHelper contract: one JSON object of headers on stdout.
  idoMcpHeaders = pkgs.writeShellApplication {
    name = "ido-mcp-headers";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      ${requireToken}
      jq -cn --rawfile t ${tokenFile} '{Authorization: "Bearer \($t | rtrimstr("\n"))"}'
    '';
  };

  # ido-api METHOD PATH [JSON] — PATH under /api/v1; a literal {space} becomes
  # the account's only space. The header goes through a file descriptor, so
  # the token is never in curl's argv.
  idoApi = pkgs.writeShellApplication {
    name = "ido-api";
    runtimeInputs = with pkgs; [
      curl
      jq
      coreutils
    ];
    text = ''
      if [ $# -lt 2 ] || [ $# -gt 3 ]; then
        echo "usage: ido-api METHOD PATH [JSON]   (PATH under /api/v1; {space} = the only space)" >&2
        exit 2
      fi
      ${requireToken}

      auth() { printf 'Authorization: Bearer %s\n' "$(tr -d '\n' < ${tokenFile})"; }
      req() {
        if [ -n "''${3-}" ]; then
          curl -sS --fail-with-body -w '\n' -X "$1" -H @<(auth) \
            -H 'content-type: application/json' --data-binary "$3" "${url}/api/v1$2"
        else
          curl -sS --fail-with-body -w '\n' -X "$1" -H @<(auth) "${url}/api/v1$2"
        fi
      }

      method=$1 path=$2 body=''${3-}
      if [[ $path == *"{space}"* ]]; then
        spaces=$(req GET /spaces)
        if [ "$(jq '.spaces | length' <<<"$spaces")" -ne 1 ]; then
          echo "ido-api: {space} needs exactly one space; put one of these in the path:" >&2
          jq -r '.spaces[] | "  \(.id)  \(.name)"' <<<"$spaces" >&2
          exit 1
        fi
        path=''${path//"{space}"/$(jq -r '.spaces[0].id' <<<"$spaces")}
      fi
      req "$method" "$path" "$body"
    '';
  };
in
{
  home.packages = [
    idoMcpHeaders
    idoApi
  ];

  home.file.".claude/skills/ido-tasks/SKILL.md".source = ../../claude/ido-tasks/SKILL.md;
}
