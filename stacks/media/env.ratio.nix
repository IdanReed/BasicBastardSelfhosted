# Rendered to /run/stack-env/media.ratio.env and read ONLY by the ratio stack
# (stacks/ratio/compose.yaml): a part named for the stack that consumes it,
# so the TorrentLeech, seedbox, Prowlarr and qBittorrent secrets stay stored
# once, here in media's secrets.sops.json.
{ secret, shared, ... }:
{
  # The ratio manager.
  PROWLARR_API_KEY = secret "PROWLARR__AUTH__APIKEY";
  QBIT_WEBUI_USER = secret "QBIT_WEBUI_USER";
  # Idan's login, as in env.nix: home's qBittorrent and autobrr's account.
  QBIT_WEBUI_PASSWORD = shared "IDAN_INITIAL_PASSWORD";
  AUTOBRR_PASSWORD = shared "IDAN_INITIAL_PASSWORD";
  TL_RSS_KEY = secret "TORRENTLEECH_RSS_KEY";
  SEEDIT4ME_USERNAME = secret "SEEDBOX_USERNAME";
  SEEDIT4ME_PASSWORD = secret "SEEDBOX_PASSWORD";
  PULSED_USERNAME = secret "SEEDBOX2_USERNAME";
  PULSED_PASSWORD = secret "SEEDBOX2_PASSWORD";
  # autobrr-init.
  TL_NICKSERV_PASSWORD = secret "TORRENTLEECH_NICKSERV_PASSWORD";
}
