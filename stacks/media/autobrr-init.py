#!/usr/bin/env python3
"""autobrr-init — declares autobrr: the TorrentLeech IRC racer feeding the
seedbox.

autobrr listens to TorrentLeech's announce channel and grabs a release within
seconds of its upload, while seeders are scarce — the window a polling search
reaches minutes late. Everything below is reconciled on every deploy over
autobrr's REST API (the same calls its web UI makes):

  1. the account (onboarded once; the stack's idan password), and a session
  2. the TorrentLeech indexer with the RSS key, and its IRC network:
     irc.torrentleech.org:7021 (TLS), #tlannounces, nick TL_NICK, NickServ only
     when TL_NICKSERV_PASSWORD is set
  3. each seedbox's qBittorrent (SEEDBOX_*, SEEDBOX2_*) as a download client,
     with autobrr's own active-download rule
  4. one filter with an action per seedbox, so every box races every grab
     (TorrentLeech allows downloading a torrent from several locations).
     ratio-picker.py bans each box's address on the others and halts if two
     of our boxes ever peer, so they only trade with other peers; it also owns
     each action's on/off (its disk gate), which this never touches on an
     existing action. Every action skips autobrr's own re-announce: it runs
     inline, so the next box's add waited until the first box's torrent
     registered (minutes); ratio-picker re-announces every box's grabs in
     parallel instead. The filter: FREELEECH ONLY (hard rule), AUTOBRR_CATEGORIES (empty: every category; never cam or
     telesync), a size window and a grabs-per-hour cap, adding to the `ratio`
     category tagged `ratio-picker` — so ratio-picker.py verifies each
     torrent private (the seedbox holds DHT/PeX/LSD off client-wide anyway),
     counts it, and rotates it like its own picks. Once the filter exists,
     ratio-picker owns its on/off (on only while the seedbox has room for a
     grab); this creates it on and turns it off only for
     AUTOBRR_FILTER_ENABLED=false, never back on.

Skipped while the RSS key or the seedbox login is a changeme placeholder.
Mutations log "autobrr-init: CHANGE: ..."; a second run must log none but the
credential writes it cannot compare (masked on read). Stdlib only.
"""

import http.cookiejar
import json
import os
import sys
import time
import urllib.error
import urllib.request

URL = os.environ.get("AUTOBRR_URL", "http://autobrr:7474").rstrip("/")
USER = os.environ.get("AUTOBRR_USER", "idan")
PASSWORD = os.environ.get("AUTOBRR_PASSWORD", "")
RSS_KEY = os.environ.get("TL_RSS_KEY", "").strip()
NICK = os.environ.get("TL_NICK", "").strip()
NICKSERV = os.environ.get("TL_NICKSERV_PASSWORD", "")


def boxes():
    """The seedboxes with a real login, as ratio-picker.py reads them: name,
    URL ({user} expanded), login, active-download cap and filter priority."""
    out = []
    for prefix in ("SEEDBOX", "SEEDBOX2"):
        user = os.environ.get(f"{prefix}_USERNAME", "").strip()
        password = os.environ.get(f"{prefix}_PASSWORD", "")
        url = os.environ.get(f"{prefix}_QBIT_URL", "").strip().rstrip("/").replace("{user}", user)
        if not url or placeholder(user) or placeholder(password):
            continue
        name = os.environ.get(f"{prefix}_NAME", "").strip() or prefix.lower()
        out.append({"name": name, "url": url, "user": user, "pass": password,
                    "max_active": int(os.environ.get(f"{prefix}_MAX_ACTIVE_DOWNLOADS", "3")),
                    "priority": int(os.environ.get(f"{prefix}_PRIORITY", "1")),
                    # Past its cap, a grab is still taken while the box
                    # downloads under this — most of its own download limit.
                    "idle_kib": int(float(os.environ.get(f"{prefix}_IDLE_BELOW_MIB", "")
                                          or IDLE_BELOW_KIB / 1024) * 1024)})
    return out


FILTER_NAME = "TorrentLeech freeleech race"

ENABLED = os.environ.get("AUTOBRR_FILTER_ENABLED", "true").lower() == "true"
FILTER = {
    "freeleech": True,
    "match_categories": os.environ.get("AUTOBRR_CATEGORIES", "Movies*,TV*,Animation*"),
    "except_categories": "Movies :: Cam,Movies :: TS/TC",
    "min_size": os.environ.get("AUTOBRR_MIN_SIZE", "1 GB"),
    "max_size": os.environ.get("AUTOBRR_MAX_SIZE", "100 GB"),
    "max_downloads": int(os.environ.get("AUTOBRR_MAX_DOWNLOADS_PER_HOUR", "2")),
    "max_downloads_unit": "HOUR",
    "delay": 0,
}
# Filter fields typed []string server-side (internal/domain/filter.go).
LIST_FIELDS = ("announce_types", "origins", "except_origins", "bonus", "resolutions",
               "codecs", "sources", "containers", "match_hdr", "except_hdr", "match_other",
               "except_other", "match_release_types", "formats", "quality", "media",
               "match_language", "except_language")
CATEGORY, TAGS = "ratio", "ratio-picker,autobrr"
# A box at its active-download cap still takes a grab while its total
# download is below this: torrents waiting for a first seeder sit at 0 B/s and
# would otherwise hold the cap and lose a race on every box.
IDLE_BELOW_KIB = int(float(os.environ.get("AUTOBRR_IDLE_BELOW_MIB", "30")) * 1024)

jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(jar))


def log(msg):
    print(f"autobrr-init: {msg}", flush=True)


def change(msg):
    log(f"CHANGE: {msg}")


def fatal(msg):
    log(f"FATAL: {msg}")
    sys.exit(1)


def call(path, method="GET", body=None, ok=(200, 201, 204)):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(f"{URL}/api/{path}", data=data, method=method,
                                 headers={"Content-Type": "application/json",
                                          "Accept": "application/json"})
    try:
        with opener.open(req, timeout=60) as r:
            raw = r.read()
            status = r.status
    except urllib.error.HTTPError as e:
        raw, status = e.read(), e.code
    if status not in ok:
        raise RuntimeError(f"{method} /api/{path} -> {status}: {raw[:300].decode(errors='replace')}")
    try:
        return status, json.loads(raw) if raw else None
    except ValueError:
        return status, raw.decode(errors="replace")


def placeholder(v):
    return not v or "changeme" in v


def wait_up():
    for _ in range(60):
        try:
            with urllib.request.urlopen(f"{URL}/api/healthz/liveness", timeout=5) as r:
                if r.status == 200:
                    return
        except Exception:  # noqa: BLE001
            pass
        time.sleep(5)
    fatal(f"autobrr never answered at {URL}")


def session():
    status, _ = call("auth/onboard", ok=(200, 204, 403, 503))
    if status in (200, 204):
        call("auth/onboard", "POST", {"username": USER, "password": PASSWORD})
        change(f"onboarded the account {USER!r}")
    try:
        call("auth/login", "POST", {"username": USER, "password": PASSWORD, "remember_me": False})
    except RuntimeError as e:
        fatal(f"login as {USER!r} refused ({e}) — the stored password is not the stack's "
              f"idan password; reset it with `autobrrctl --config /config change-password {USER}`")


def indexer():
    _, have = call("indexer")
    tl = next((i for i in have or [] if i.get("identifier") == "torrentleech"), None)
    if tl:
        # The RSS key is masked on read, so it is written every run: a key
        # corrected in sops would otherwise never reach an existing indexer.
        call(f"indexer/{tl['id']}", "PUT", {
            "id": tl["id"], "name": tl["name"], "identifier": tl["identifier"],
            "identifier_external": tl.get("identifier_external") or tl["name"],
            "enabled": True, "implementation": tl.get("implementation") or "irc",
            "base_url": tl.get("base_url") or "", "use_proxy": False, "proxy_id": 0,
            "settings": {"rsskey": RSS_KEY}})
        log("OK: TorrentLeech indexer present (RSS key rewritten)")
        return tl
    _, schema = call("indexer/schema")
    d = next(i for i in schema if i.get("identifier") == "torrentleech")
    body = {"enabled": True, "identifier": d["identifier"],
            "identifier_external": d.get("identifier_external") or d["name"],
            "implementation": d.get("implementation", "irc"), "name": d["name"],
            "base_url": (d.get("urls") or [""])[0], "settings": {"rsskey": RSS_KEY},
            "irc": {"nick": NICK}}
    _, tl = call("indexer", "POST", body)
    change(f"added the TorrentLeech indexer (id {tl.get('id')})")
    irc_network(d["irc"])
    return tl


def irc_network(defn):
    _, nets = call("irc")
    net = next((n for n in nets or [] if n.get("server") == defn["server"]), None)
    auth = ({"mechanism": "NICKSERV", "account": NICK, "password": NICKSERV}
            if NICKSERV else {"mechanism": "NONE"})
    channels = [c["name"] if isinstance(c, dict) else c for c in defn["channels"]]
    if net is None:
        call("irc", "POST", {
            "name": defn["network"], "pass": "", "enabled": True, "connected": False,
            "server": defn["server"], "port": defn["port"], "tls": defn["tls"],
            "tls_skip_verify": False, "nick": NICK, "auth": auth, "invite_command": "",
            "channels": [{"id": 0, "enabled": True, "name": c, "password": "",
                          "detached": False, "monitoring": False} for c in channels]})
        change(f"added the IRC network {defn['server']}:{defn['port']} as {NICK!r}, "
               f"channels {channels}")
        return
    if not net.get("enabled") or net.get("nick") != NICK:
        net.update({"enabled": True, "nick": NICK, "auth": auth})
        call(f"irc/network/{net['id']}", "PUT", net)
        change(f"IRC network {defn['server']} enabled as {NICK!r}")
    else:
        log(f"OK: IRC network {defn['server']} present, enabled, nick {NICK!r}")


def ensure_irc():
    _, schema = call("indexer/schema")
    d = next(i for i in schema if i.get("identifier") == "torrentleech")
    irc_network(d["irc"])


def client(box):
    name, url, cap, idle = box["name"], box["url"], box["max_active"], box["idle_kib"]
    dc = {"name": name, "type": "QBITTORRENT", "enabled": True, "host": url,
          "port": 0, "tls": url.startswith("https"), "tls_skip_verify": False,
          "username": box["user"], "password": box["pass"],
          "settings": {"basic": {"auth": True, "username": box["user"], "password": box["pass"]},
                       # At the cap, autobrr compares the client's TOTAL
                       # download speed (KiB/s) with the threshold. Disk is
                       # ratio-picker's gate (every minute), not this rule's.
                       "rules": {"enabled": True, "max_active_downloads": cap,
                                 "ignore_slow_torrents": True,
                                 "ignore_slow_torrents_condition": "MAX_DOWNLOADS_REACHED",
                                 "download_speed_threshold": idle,
                                 "upload_speed_threshold": 0}}}
    call("downloaders/test", "POST", dc)
    _, have = call("downloaders")
    cur = next((c for c in have or [] if c.get("name") == name), None)
    if cur is None:
        _, cur = call("downloaders", "POST", dc)
        change(f"added the {name} qBittorrent, max {cap} active")
        return cur
    # Credentials are masked on read, so they are written every run; the
    # rule is compared.
    rules = (cur.get("settings") or {}).get("rules") or {}
    call("downloaders", "PUT", dict(dc, id=cur["id"]))
    if (rules.get("max_active_downloads") != cap or not rules.get("enabled")
            or not rules.get("ignore_slow_torrents")
            or rules.get("download_speed_threshold") != idle):
        change(f"{name}: at most {cap} active downloads, unless the box downloads "
               f"under {idle // 1024} MiB/s in all")
    else:
        log(f"OK: {name} client present (credentials rewritten)")
    return cur


def action(name, client_id):
    return {"name": name, "type": "QBITTORRENT", "enabled": True, "client_id": client_id,
            "category": CATEGORY, "tags": TAGS, "paused": False, "ignore_rules": False,
            "skip_hash_check": False, "first_last_piece_prio": False, "content_layout": "",
            "priority": "", "save_path": "", "download_path": "", "limit_upload_speed": 0,
            "limit_download_speed": 0, "limit_ratio": 0, "limit_seed_time": 0,
            "reannounce_skip": True, "reannounce_delete": False, "reannounce_interval": 7,
            "reannounce_max_attempts": 25, "webhook_host": "", "webhook_type": "",
            "webhook_method": "", "webhook_data": "", "webhook_headers": []}


def drop_box_filters():
    """Remove the per-box filters an earlier layout declared: they would race
    a release a second time on a box the shared filter already sent it to."""
    _, have = call("filters")
    for f in have or []:
        if f.get("name", "").startswith(FILTER_NAME + " ("):
            call(f"filters/{f['id']}", "DELETE")
            change(f"removed the per-box filter {f['name']!r}")


def filt(tl, clients):
    """`clients`: (box, client id) for every declared box."""
    _, have = call("filters")
    cur = next((f for f in have or [] if f.get("name") == FILTER_NAME), None)
    created = cur is None
    if created:
        # The web form's create body: these lists are NOT NULL columns.
        _, cur = call("filters", "POST", {"name": FILTER_NAME, "enabled": False,
                                          "resolutions": [], "codecs": [], "sources": [],
                                          "containers": [], "origins": []})
        change(f"added the filter {FILTER_NAME!r}")
    _, full = call(f"filters/{cur['id']}")
    # A read omits empty lists; the columns behind them are NOT NULL.
    for k in LIST_FIELDS:
        if full.get(k) is None:
            full[k] = []
    declared = dict(FILTER, priority=1)
    want = dict(full, **declared)
    want["indexers"] = [{"id": tl["id"], "name": tl["name"], "identifier": tl["identifier"]}]
    acts = full.get("actions") or []
    names = {box["name"] for box, _ in clients}
    want["actions"], drift = [], []
    for box, client_id in clients:
        mine = next((a for a in acts if a.get("name") == box["name"]), None)
        act = action(box["name"], client_id)
        if mine:
            act["id"], act["filter_id"] = mine["id"], full["id"]
            # The picker's disk gate owns on/off; a read omits enabled=false.
            act["enabled"] = bool(mine.get("enabled"))
        if mine is None or any(mine.get(k) != act[k]
                               for k in ("client_id", "category", "tags", "reannounce_skip")):
            drift.append(f"action {box['name']}")
        want["actions"].append(act)
    # Only our boxes' actions: anything else would race outside the gate.
    if any(a.get("name") not in names for a in acts):
        drift.append("foreign actions")
    # A read omits zero values too: compare a missing one as its type's zero.
    drift += [k for k, v in declared.items()
              if (full.get(k) if full.get(k) is not None else type(v)()) != v]
    # A read omits enabled=false, so `want` keeps the picker's setting as read.
    want["enabled"] = bool(full.get("enabled"))
    if created or (not ENABLED and want["enabled"]):
        want["enabled"] = ENABLED
        drift.append("enabled")
    if drift:
        call(f"filters/{full['id']}", "PUT", want)
        change(f"filter {FILTER_NAME!r}: {', '.join(drift)} -> freeleech only, "
               f"{FILTER['match_categories'] or 'any category'}, "
               f"{FILTER['min_size']}..{FILTER['max_size']}, "
               f"{FILTER['max_downloads'] or 'unlimited'}/hour, enabled={want['enabled']}, to "
               f"{', '.join(sorted(names))} as {CATEGORY}/{TAGS}")
    else:
        log(f"OK: filter {FILTER_NAME!r} as declared")


def main():
    if placeholder(RSS_KEY) or not boxes() or not NICK:
        log("OK: the TorrentLeech RSS key, every seedbox login or the nick is still unset - "
            "nothing to declare")
        return
    if placeholder(PASSWORD):
        fatal("AUTOBRR_PASSWORD is unset")
    wait_up()
    session()
    tl = indexer()
    ensure_irc()
    failed, clients = [], []
    for box in boxes():
        try:
            clients.append((box, client(box)["id"]))
        except RuntimeError as e:
            # One box down (its client not running, a login refused) must not
            # leave the others undeclared; it keeps no action until it is back.
            log(f"WARN: {box['name']}: {e}"[:400])
            failed.append(box["name"])
    if clients:
        drop_box_filters()
        filt(tl, clients)
    if failed:
        fatal(f"not declared: {', '.join(failed)} - the next deploy retries")
    log("done")


if __name__ == "__main__":
    main()
