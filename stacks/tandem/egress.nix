# Outbound policy for the tandem stack (nixos/modules/egress.nix).
#
# The server's one outbound call is Authentik's JWKS (the token signing keys),
# fetched lazily on the first sync, after HABITS_JWKS_TTL_SECS, and on a token
# with an unknown `kid`. compose.yaml pins auth.idanreed.com to the VPS's
# tailnet IP, so that IP is the whole allow-list. Nothing else leaves: no
# update check, no telemetry, and the dashboard's assets are embedded.
{
  mode = "deny";
  allow = [
    {
      to = "100.64.0.1/32";
      port = 443;
      why = "Authentik JWKS for verifying the apps' bearer tokens (auth.idanreed.com, pinned to the VPS's tailnet IP by extra_hosts)";
    }
  ];
}
