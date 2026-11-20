{ config, pkgs, ... }:

# qBittorrent's listen socket on the VPN
# qBittorrent runs in gluetun's netns. When gluetun reconnects it re-creates
# tun0, and qBittorrent keeps listening on the addresses it had: nothing answers
# on the forwarded port, so no peer can dial in ("firewalled") and downloads
# find only the peers qBittorrent dials itself. Moving the listen port away and
# back makes it bind every current address again. The check reads the sockets,
# not connection_status, which also says firewalled while nobody has dialled in
# yet.
{
  systemd.services.qbit-listen = {
    description = "Re-bind qBittorrent's listen port on the VPN interface";
    after = [ "docker.service" ];
    onFailure = [ "notify-failure@%n.service" ];
    path = [ config.virtualisation.docker.package ] ++ (with pkgs; [ coreutils gnugrep jq ]);
    serviceConfig.Type = "oneshot";
    script = ''
      api=http://127.0.0.1:8080/api/v2
      # Loopback inside the netns: qbit-init turns WebUI auth off for it.
      q() { docker exec gluetun wget -qO- -T 15 "$@"; }
      listening() { docker exec gluetun netstat -ltn | grep -q " $tun:$port "; }
      stamp=/run/qbit-listen.failed

      tun=$(docker exec gluetun ip -4 -o addr show tun0 2>/dev/null | grep -o 'inet [0-9.]*' | cut -d' ' -f2 || true)
      port=$(q "$api/app/preferences" 2>/dev/null | jq -r '.listen_port // empty' || true)
      if [ -z "$tun" ] || [ -z "$port" ]; then
        # The tunnel or qBittorrent is down: gluetun's healthcheck and
        # unhealthy-containers own that.
        echo "skip: no tunnel address or no qBittorrent"
        exit 0
      fi

      if listening; then
        rm -f "$stamp"
        echo "listening on $tun:$port"
        exit 0
      fi

      echo "not listening on $tun:$port (the tunnel was re-created); moving the port away and back"
      q --post-data "json={\"listen_port\":$((port + 1))}" "$api/app/setPreferences"
      sleep 3
      q --post-data "json={\"listen_port\":$port}" "$api/app/setPreferences"
      sleep 5
      if listening; then
        rm -f "$stamp"
        echo "re-bound: listening on $tun:$port"
        exit 0
      fi

      echo "still not listening on $tun:$port after the re-bind"
      # Alert once per outage, not every run.
      if [ -e "$stamp" ]; then
        echo "(already notified)"
        exit 0
      fi
      touch "$stamp"
      exit 1
    '';
  };

  systemd.timers.qbit-listen = {
    description = "Timer for the qBittorrent listen-socket check";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*:0/5";
      OnBootSec = "5min";
      Persistent = false;
      Unit = "qbit-listen.service";
    };
  };
}
