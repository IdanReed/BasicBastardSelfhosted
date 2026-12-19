{ pkgs, ... }:

# Idun from Claude Code: its MCP server (/api/mcp) adds, schedules and moves
# tasks; `idun-api` covers what MCP can't — a position inside a section or a
# day (REST placement). The `idun-tasks` skill says which to use. Both read the
# token sops-nix renders (modules/nixos/idun.nix), so it never lands in
# ~/.claude.json or a transcript.
#
# Claude Code owns ~/.claude.json, so the server is registered once by hand:
#   claude mcp add-json -s user idun '{"type":"http","url":"https://idun.svc.idanreed.com/api/mcp","headersHelper":"idun-mcp-headers"}'
# A headersHelper runs only in a workspace whose trust dialog was accepted.
let
  url = "https://idun.svc.idanreed.com";
  tokenFile = "/run/secrets/idun/mcp-token";

  requireToken = ''
    if [ ! -r ${tokenFile} ]; then
      echo "idun: ${tokenFile} is missing. Add idun/mcp-token with" >&2
      echo "  sopsedit nixos-de/secrets.sops.yaml, then nrs." >&2
      exit 1
    fi
  '';

  # Claude Code's headersHelper contract: one JSON object of headers on stdout.
  idunMcpHeaders = pkgs.writeShellApplication {
    name = "idun-mcp-headers";
    runtimeInputs = [ pkgs.jq ];
    text = ''
      ${requireToken}
      jq -cn --rawfile t ${tokenFile} '{Authorization: "Bearer \($t | rtrimstr("\n"))"}'
    '';
  };

  # idun-api METHOD PATH [JSON] — PATH under /api/v1; a literal {space} becomes
  # the account's only space. The header goes through a file descriptor, so
  # the token is never in curl's argv.
  idunApi = pkgs.writeShellApplication {
    name = "idun-api";
    runtimeInputs = with pkgs; [
      curl
      jq
      coreutils
    ];
    text = ''
      if [ $# -lt 2 ] || [ $# -gt 3 ]; then
        echo "usage: idun-api METHOD PATH [JSON]   (PATH under /api/v1; {space} = the only space)" >&2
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
          echo "idun-api: {space} needs exactly one space; put one of these in the path:" >&2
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
    idunMcpHeaders
    idunApi
  ];

  home.file.".claude/skills/idun-tasks/SKILL.md".source = ../../claude/idun-tasks/SKILL.md;
}
