#!/usr/bin/env python3
"""ratio-picker — builds TorrentLeech ratio from fresh, in-demand freeleech
releases, and seeds them forever, on one or two qBittorrents.

Clients ("targets"), in priority order:
  seedbox  rented seedboxes' qBittorrents behind basic auth (SEEDBOX_* and
           SEEDBOX2_*: URL, login, tunables; each off while its login is a
           changeme placeholder), highest <PREFIX>_PRIORITY first. autobrr
           races every grab on every box with room (one filter, an action per
           box — TorrentLeech allows downloading from several locations). Our
           boxes must never trade between themselves, which would credit
           upload for nothing: every client bans every seedbox's address
           (resolved from its URL, plus <PREFIX>_PEER_IPS), and a torrent held
           by two of our clients is checked each pass — one of our addresses
           among its peers stops it and HALTS. Each serves only TorrentLeech, so
           the picker also holds DHT, PeX and LSD off for the whole client,
           with its download cap and disk threads (SEEDBOX_DL_LIMIT_MIB,
           SEEDBOX_ASYNC_IO_THREADS): its shared disk cannot write a full-speed
           download and serve reads at once, and an upload starved of reads
           earns nothing. Its disk is small, so it ROTATES: when a better pick
           does not fit, or autobrr (which feeds it too, tagged like a pick)
           has eaten into its reserve, the picker deletes (with data) torrents
           whose swarm demand is clearly lower — and only ones that already met
           TorrentLeech's per-torrent minimum: 1:1, or ROTATE_MIN_SEED_DAYS of
           seeding. Never one that met neither: that would be a hit-and-run.
           With TL_HNR_EXEMPT (a VIP account) every finished torrent has met
           it, and the hand-offs below never run.
           HANDS OFF: while the box has no room for a race, its quietest
           torrents still under that minimum go to home too — home downloads
           them from the swarm, only when TorrentLeech still lists them
           freeleech (same size, freeleech flag), never from the seedbox
           itself (home bans its address: a transfer between our own clients
           is upload the tracker would credit for nothing), and seeds them for
           good. Once home verifies a complete private copy, the seedbox's
           copy counts as having met the minimum and may rotate out. Five days
           before SEEDBOX_EXPIRES every torrent under the minimum is handed
           off, quiet or not.
  home     this stack's qBittorrent (gluetun:8080), saving under
           /data/downloads/ratio: no arr imports it, probe-downloads skips it,
           ClamAV still scans it. DHT/PeX/LSD stay on here for the public path;
           its private torrents ignore them. It sits in gluetun's netns, and a
           VPN reconnect re-creates the tunnel interface without qBittorrent
           listening on it again: peers' connections are refused and only the
           ones it dials upload. Two passes in a row reporting "firewalled"
           bounce its listen port, which re-opens every listener.
           Its download link is the VPN tunnel's, capped well below the line,
           and a pick earns only if it finishes while its swarm still wants
           it: so only the RATIO_FOCUS_DOWNLOADS picks whose swarms want them
           most, and every hand-off, download at full speed; the rest trickle
           (RATIO_TRICKLE_KIB) until one of them leads. Spread evenly, a dozen
           picks each crawled for hours and finished after the leechers had
           gone.

Between passes, a thread per seedbox re-announces its fresh autobrr grabs.
TorrentLeech announces a release on IRC before its tracker registers it:
mostly 1-5 minutes later, and about one in five (moderated) 20-40 minutes
later or never. Until then every announce is refused ("unregistered torrent"),
and the swarm's first leechers go to whichever racer re-announces first once
it is registered. So every grab with no working tracker yet is re-announced
every RATIO_REANNOUNCE_SECONDS for RATIO_REANNOUNCE_EARLY_MINUTES after its
add, then every RATIO_REANNOUNCE_LATE_SECONDS up to
RATIO_REANNOUNCE_LATE_MINUTES; past that the passes' unregistered clean-up
takes over. A registration one box sees is re-announced on the others at
once. Each thread has its own session, so one box's slow API never delays
another's, and it logs each grab's registration delay (TRACKER).

Every RATIO_INTERVAL_MINUTES:
  1. Verifies every torrent it added, on every target: qBittorrent must report
     it private with DHT, PeX and LSD disabled (status 0). A failure stops that
     torrent, alerts ntfy and HALTS all picking until restarted — TorrentLeech
     bans clients that leak private torrents.
  2. Logs a STATS line per target, and the TorrentLeech totals.
  3. Searches TorrentLeech's newest Movies and TV pages once, through Prowlarr,
     and hands each pick to the first target with room, never one either target
     already has. There is no size budget: upload per GB downloaded tracks a
     swarm's demand whatever the size, so picks are ranked by demand (fresher
     first) and limited only by what is scarce — download slots (time on the
     link and disk I/O) and real free disk, less what in-flight downloads still
     need and a reserve.
     Hard rules, not configurable: freeleech only (downloads count zero),
     Movies/TV only, the .torrent's private flag. Shared tunables: age relative
     to the feed's newest release (TorrentLeech's clock runs ahead of ours),
     leechers, seeders, demand (leechers per seeder), smallest size; the
     age, leecher and demand floors are per target, so the seedbox can race
     only the freshest while home also collects the long tail.

On home the picker never removes a torrent and sets no ratio or time limit;
on the seedbox it removes only torrents at or past 1:1, seeded 14 days, or
seeded on by home. Neither can produce a hit-and-run. SEEDBOX_EXPIRES (a date) warns, five days ahead, of every seedbox
torrent still under 1:1 and starts handing them all off. RATIO_DRY_RUN=true logs every decision and adds nothing.
Logs are one line per event, `ratio-picker: LEVEL: [target] ...`, LEVEL in OK,
PICK, ADD, REMOVE, SKIP, STATS, TRACKER, WARN, ALERT. Stdlib only.
"""

import base64
import copy
import hashlib
import http.cookiejar
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone


def env_bool(name, default):
    return os.environ.get(name, str(default)).strip().lower() in ("1", "true", "yes", "on")


def env_num(name, default, cast=float):
    raw = os.environ.get(name, "").strip()
    return cast(raw) if raw else default


PROWLARR = os.environ.get("PROWLARR_URL", "http://prowlarr:9696").rstrip("/")
# With the RSS key, a TorrentLeech .torrent is fetched from TorrentLeech itself
# (as autobrr does), not through Prowlarr's /download proxy: every proxied grab
# is a Prowlarr SQLite write, and its "database is locked" failures bench the
# indexer. Prowlarr stays the fallback.
TL_RSS_KEY = os.environ.get("TL_RSS_KEY", "").strip()
# autobrr feeds the seedbox blind to its disk; the picker switches autobrr's
# filter off while the seedbox cannot place its largest grab, and back on once
# rotation frees the room.
AUTOBRR_URL = os.environ.get("AUTOBRR_URL", "").rstrip("/")
AUTOBRR_USER = os.environ.get("AUTOBRR_USER", "idan")
AUTOBRR_PASSWORD = os.environ.get("AUTOBRR_PASSWORD", "")
# Each seedbox is one action on autobrr's shared filter (AUTOBRR_FILTER).
AUTOBRR_NEED = env_num("AUTOBRR_NEED_GB", 100) * 1e9
# autobrr can grab several releases within one pass's interval: the gate
# alone runs this often in between.
GATE_INTERVAL = 60
PROWLARR_KEY = os.environ["PROWLARR_API_KEY"]
NTFY_URL = os.environ.get("NTFY_URL", "http://ntfy/media")
# The freeleech-only copy media-init adds (every result a candidate), else the
# full listing. Each result's freeleech flag is still checked.
INDEXERS = [i.strip() for i in os.environ.get(
    "RATIO_INDEXERS", "TorrentLeech (freeleech),TorrentLeech").split(",") if i.strip()]

DRY_RUN = env_bool("RATIO_DRY_RUN", True)
INTERVAL = env_num("RATIO_INTERVAL_MINUTES", 20) * 60
MIN_SIZE = env_num("RATIO_MIN_TORRENT_GB", 0.3) * 1e9
MIN_SEEDERS = env_num("RATIO_MIN_SEEDERS", 1, int)
ROTATE_MIN_RATIO = 1.0   # TorrentLeech's per-torrent minimum; not configurable
# The seeding-time alternative to 1:1. TorrentLeech sets it per user class;
# 14 days sits above it — raise it, never lower it below the class's figure.
ROTATE_MIN_SEED_DAYS = max(14.0, env_num("SEEDBOX_ROTATE_MIN_SEED_DAYS", 14))
# A TorrentLeech VIP account is exempt from hit-and-run: any finished torrent
# may rotate out, and nothing needs handing off. Set false if that lapses.
HNR_EXEMPT = env_bool("TL_HNR_EXEMPT", False)
SEEDBOX_EXPIRES = os.environ.get("SEEDBOX_EXPIRES", "").strip()
# Hand-offs per pass, and how many may download at home at once — on top of
# home's own picks: each one finished frees seedbox disk for a race.
HANDOFF_PER_RUN = env_num("SEEDBOX_HANDOFF_PER_RUN", 2, int)
HANDOFF_MAX_ACTIVE = env_num("SEEDBOX_HANDOFF_MAX_ACTIVE", 4, int)
HANDOFF_TAG = "handoff"
FOCUS = env_num("RATIO_FOCUS_DOWNLOADS", 3, int)
TRICKLE = int(env_num("RATIO_TRICKLE_KIB", 256) * 1024)

CATEGORY = "ratio"
TAG = "ratio-picker"
# Newznab: 2000-2999 Movies, 5000-5999 TV. Indexer-specific ids (100000+) are
# ignored; every TorrentLeech release also carries a standard one.
ALLOWED_CATS = ((2000, 2999), (5000, 5999))
HEARTBEAT = "/tmp/ratio-picker-alive"
# States that hold a download slot. stalledDL does not: a swarm whose seeders left
# can stall a torrent for hours, and qBittorrent itself stops counting it
# (dont_count_slow_torrents) — it finishes whenever a seeder returns.
DOWNLOADING = {"downloading", "metaDL", "forcedMetaDL", "queuedDL",
               "forcedDL", "checkingDL", "allocating"}

halted = None          # reason string once a private-flag check fails
verified = set()       # (target, hash) pairs whose private status has been confirmed
seen_guids = set()     # releases already judged, to fetch each .torrent once
seeded_home = set()    # hashes a non-rotating target holds complete and verified
no_handoff = set()     # seedbox hashes not to hand off: no longer freeleech, or refused
unregistered = {}      # (target, hash) -> passes in a row the tracker disowned it
UNREGISTERED = re.compile(r"unregistered|not registered", re.I)
# Passes in a row before an unregistered pick is deleted. TorrentLeech can
# hold a release unregistered for half an hour or more after announcing it
# (moderation) and then register it, hot: deleting sooner throws away a race.
UNREGISTERED_PASSES = env_num("RATIO_UNREGISTERED_PASSES", 6, int)
# The seedbox re-announcer (see the docstring); autobrr's own is off (its
# loop holds the next box's add until the first box's torrent registers).
REANNOUNCE_EARLY = env_num("RATIO_REANNOUNCE_SECONDS", 3)
REANNOUNCE_EARLY_WINDOW = env_num("RATIO_REANNOUNCE_EARLY_MINUTES", 5) * 60
REANNOUNCE_LATE = env_num("RATIO_REANNOUNCE_LATE_SECONDS", 60)
REANNOUNCE_LATE_WINDOW = env_num("RATIO_REANNOUNCE_LATE_MINUTES", 60) * 60
AUTOBRR_TAG = "autobrr"
STOPPED = re.compile(r"^(stopped|paused)|^(error|missingFiles)$")
# A tracker message asking a client to slow down: that grab drops to the
# late cadence.
SLOW_DOWN = re.compile(r"too (fast|often|many|frequent)|slow down|rate.?limit|min.? interval", re.I)


_log_lock = threading.Lock()


def log(level, msg):
    with _log_lock:  # the re-announcer threads log too
        print(f"ratio-picker: {level}: {msg}", flush=True)


def ntfy(title, msg, priority="high"):
    try:
        req = urllib.request.Request(NTFY_URL, data=msg.encode(), method="POST",
                                     headers={"Title": title, "Priority": priority,
                                              "Tags": "ratio"})
        urllib.request.urlopen(req, timeout=10).read()
    except Exception as e:  # noqa: BLE001
        log("WARN", f"ntfy unreachable ({e}) - alert was: {title}: {msg}")


def gb(n):
    return f"{n / 1e9:.1f} GB"


def placeholder(v):
    return not v or "changeme" in v


# ---------------------------------------------------------------------------
# Prowlarr
# ---------------------------------------------------------------------------
def prowlarr(path, raw=False, timeout=120, tries=3):
    """GET from Prowlarr, retried: a search that hit Prowlarr's own SQLite lock
    ("database is locked") fails with 400, and Prowlarr then benches the
    indexer for a minute ("all selected indexers being unavailable") — so that
    case waits the backoff out."""
    shown = path.split("?")[0]
    for attempt in range(1, tries + 1):
        req = urllib.request.Request(PROWLARR + path, headers={"X-Api-Key": PROWLARR_KEY})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                body = r.read()
            return body if raw else json.loads(body or b"null")
        except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError) as e:
            detail = ""
            if isinstance(e, urllib.error.HTTPError):
                detail = e.read().decode(errors="replace")[:200].replace("\n", " ")
            if attempt == tries:
                raise RuntimeError(f"Prowlarr {shown}: {e} {detail}".strip()) from None
            # A benched indexer ("all selected indexers being unavailable", or
            # a 429 "disabled till <Prowlarr's local time>") is benched for about
            # a minute after a failure: wait that out.
            wait = 70 if ("unavailable" in detail or "disabled till" in detail) else 15
            log("WARN", f"Prowlarr {shown} failed ({e} {detail[:90]}".strip()
                        + f") - retry {attempt}/{tries - 1} in {wait}s")
            time.sleep(wait)


# ---------------------------------------------------------------------------
# qBittorrent targets
# ---------------------------------------------------------------------------
class Target:
    def __init__(self, name, url, user, password, *, basic_auth, save_path,
                 private_only, max_active, min_free_gb, max_adds,
                 min_leechers, min_demand, max_age_h, rotate=False, tunnel=False,
                 tuning=None, priority=0, disk_gb=0, traffic_tb=0, traffic_base_tb=0,
                 throttle_mbit=10):
        self.name, self.url = name, url.rstrip("/")
        self.user, self.password = user, password
        self.save_path, self.private_only, self.rotate = save_path, private_only, rotate
        self.tunnel, self.firewalled = tunnel, 0
        self.priority = priority
        self.ips = set()  # a seedbox's own addresses, which every other client bans
        self.disk = disk_gb * 1e9  # 0: the filesystem's free space is the limit
        # A monthly traffic allowance (0: none): the client's all-time upload
        # plus download, less what it had moved before this period.
        self.traffic_quota, self.traffic_base = traffic_tb * 1e12, traffic_base_tb * 1e12
        self.traffic_used, self.over_quota = 0, False
        # The host's throttle past the allowance; a box seen moving faster
        # than twice it in the last half hour is not throttled, whatever our
        # counter says (it counts differently from the host's).
        self.throttle = throttle_mbit * 1e6 / 8
        self.speeds = []  # (time, up + down bytes/s) samples
        self.max_active, self.max_adds = max_active, max_adds
        self.min_free = min_free_gb * 1e9
        self.free = 0
        self.min_leechers, self.min_demand, self.max_age_h = min_leechers, min_demand, max_age_h
        self.tuning = tuning or {}
        self.headers = {"Referer": self.url}
        if basic_auth:
            token = base64.b64encode(f"{user}:{password}".encode()).decode()
            self.headers["Authorization"] = f"Basic {token}"
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))
        self.torrents = []
        self.timeout = 60

    def log(self, level, msg):
        log(level, f"[{self.name}] {msg}")

    def open(self, req, timeout):
        """One retry when a connection timed out before the request went
        through (connect or TLS handshake): a busy box's web front now and
        then hangs one connection while a new one gets straight through."""
        try:
            return self.opener.open(req, timeout=timeout)
        except urllib.error.HTTPError:
            raise
        except urllib.error.URLError as e:
            if not isinstance(e.reason, TimeoutError):
                raise
            return self.opener.open(req, timeout=timeout)

    def login(self):
        # Success is a session cookie — SID before 5.x, QBT_SID_<port> since,
        # with "Ok." or an empty 204 body; a wrong password is a 200 "Fails.".
        data = urllib.parse.urlencode({"username": self.user, "password": self.password}).encode()
        req = urllib.request.Request(f"{self.url}/api/v2/auth/login", data=data,
                                     headers=self.headers)
        with self.open(req, 30) as r:
            body = r.read().strip()
        if body == b"Fails." or not any("SID" in c.name for c in self.jar):
            raise RuntimeError(f"{self.name}: qBittorrent refused the WebUI login ({body[:40]!r})")

    def call(self, path, data=None, content_type=None, retry=True, raw=False):
        headers = dict(self.headers)
        payload = data
        if content_type:
            headers["Content-Type"] = content_type
        elif data is not None:
            payload = urllib.parse.urlencode(data).encode()
        req = urllib.request.Request(f"{self.url}/api/v2/{path}", data=payload, headers=headers)
        try:
            with self.open(req, self.timeout) as r:
                body = r.read()
        except urllib.error.HTTPError as e:
            if e.code == 403 and retry:
                self.login()
                return self.call(path, data, content_type, retry=False, raw=raw)
            raise
        if raw:
            return body
        try:
            return json.loads(body)
        except ValueError:
            return body.decode(errors="replace").strip()

    def mine(self):
        return [t for t in self.torrents if TAG in (t.get("tags") or "").split(", ")]


SEEDBOX_PREFIXES = ("SEEDBOX", "SEEDBOX2")


def seedbox_name(prefix):
    return os.environ.get(f"{prefix}_NAME", "").strip() or prefix.lower()


# The shared filter autobrr-init.py declares; each box is one of its actions.
AUTOBRR_FILTER = "TorrentLeech freeleech race"


def peer_ips(prefix, url):
    """The addresses a seedbox's peers see: its URL's host, resolved, and any
    <PREFIX>_PEER_IPS (a box whose torrent traffic leaves from elsewhere)."""
    ips = {x.strip() for x in os.environ.get(f"{prefix}_PEER_IPS", "").split(",") if x.strip()}
    try:
        host = urllib.parse.urlparse(url).hostname
        ips |= {a[4][0] for a in socket.getaddrinfo(host, None)}
    except OSError as e:
        log("WARN", f"{prefix}: cannot resolve {url}'s host ({e}) - only {sorted(ips) or 'no'} "
                    f"addresses to ban")
    return ips


def targets_from_env():
    """Seedboxes by priority (highest first — the picker fills them in that
    order, and autobrr tries their filters in it), then home. A seedbox's
    settings are <PREFIX>_*; one is off while its URL or login is unset."""
    out = []
    for prefix in SEEDBOX_PREFIXES:
        env = lambda k, d=None, cast=float: env_num(f"{prefix}_{k}", d, cast)  # noqa: E731
        name = seedbox_name(prefix)
        user = os.environ.get(f"{prefix}_USERNAME", "").strip()
        password = os.environ.get(f"{prefix}_PASSWORD", "")
        # {user} in the URL: a PMSS box's path carries the login name.
        url = os.environ.get(f"{prefix}_QBIT_URL", "").strip().replace("{user}", user)
        if not url or placeholder(user) or placeholder(password):
            log("OK", f"{name} target off (no {prefix}_QBIT_URL, or its login is a placeholder)")
            continue
        box = Target(
            name, url, user, password, basic_auth=True, save_path=None,
            private_only=True, rotate=True, priority=env("PRIORITY", 1, int),
            # A shared box's filesystem reports the whole server's free space;
            # DISK_GB is the account's quota.
            disk_gb=env("DISK_GB", 0),
            # Past its allowance the host throttles the box: it stops racing
            # (autobrr action off, no picks) until TRAFFIC_BASE_TB is moved
            # to the counter's value at the reset.
            traffic_tb=env("TRAFFIC_TB", 0), traffic_base_tb=env("TRAFFIC_BASE_TB", 0),
            throttle_mbit=env("THROTTLE_MBIT", 10),
            max_active=env("MAX_ACTIVE_DOWNLOADS", 3, int),
            min_free_gb=env("MIN_FREE_GB", 50),
            max_adds=env("MAX_ADDS_PER_RUN", 2, int),
            min_leechers=env("MIN_LEECHERS", 5, int),
            min_demand=env("MIN_DEMAND", 0.8),
            max_age_h=env("MAX_AGE_HOURS", 8),
            # Unlimited upload slots and connections: a race is won by serving
            # every leecher at once (PMSS ships 4 slots per torrent).
            tuning={"dl_limit": int(env("DL_LIMIT_MIB", 0) * 1048576),
                    "async_io_threads": env("ASYNC_IO_THREADS", 8, int),
                    "max_uploads": -1, "max_uploads_per_torrent": -1,
                    "max_connec": -1, "max_connec_per_torrent": -1,
                    # libtorrent 1.2's own cache (MiB): batches writes, serves
                    # a race's freshest pieces from RAM. Only where set.
                    **({"disk_cache": env("DISK_CACHE_MIB", 0, int)}
                       if env("DISK_CACHE_MIB", 0, int) else {})})
        box.ips = peer_ips(prefix, url)
        out.append(box)
    out.sort(key=lambda t: -t.priority)
    out.append(Target(
        "home", os.environ.get("QBIT_URL", "http://gluetun:8080"),
        os.environ["QBIT_WEBUI_USER"], os.environ["QBIT_WEBUI_PASSWORD"],
        basic_auth=False, save_path="/data/downloads/ratio", private_only=False, tunnel=True,
        max_active=env_num("RATIO_MAX_ACTIVE_DOWNLOADS", 1, int),
        min_free_gb=env_num("RATIO_MIN_FREE_GB", 3000),
        max_adds=env_num("RATIO_MAX_ADDS_PER_RUN", 1, int),
        min_leechers=env_num("RATIO_MIN_LEECHERS", 5, int),
        min_demand=env_num("RATIO_MIN_DEMAND", 1.0),
        max_age_h=env_num("RATIO_MAX_AGE_HOURS", 6)))
    return out


# ---------------------------------------------------------------------------
# .torrent decoding — just enough bencode for the private flag and info hash
# ---------------------------------------------------------------------------
def bdecode(data, i=0, spans=None):
    c = data[i:i + 1]
    if c == b"i":
        end = data.index(b"e", i)
        return int(data[i + 1:end]), end + 1
    if c == b"l":
        i, out = i + 1, []
        while data[i:i + 1] != b"e":
            v, i = bdecode(data, i, spans)
            out.append(v)
        return out, i + 1
    if c == b"d":
        i, out = i + 1, {}
        while data[i:i + 1] != b"e":
            k, i = bdecode(data, i, spans)
            start = i
            v, i = bdecode(data, i, spans)
            if k == b"info" and spans is not None:
                spans["info"] = (start, i)
            out[k] = v
        return out, i + 1
    colon = data.index(b":", i)
    n = int(data[i:colon])
    return data[colon + 1:colon + 1 + n], colon + 1 + n


def torrent_facts(raw):
    """(info_hash_v1, private, total_bytes) of a .torrent file."""
    spans = {}
    meta, _ = bdecode(raw, 0, spans)
    info = meta[b"info"]
    start, end = spans["info"]
    size = info.get(b"length") or sum(f.get(b"length", 0) for f in info.get(b"files", []))
    return hashlib.sha1(raw[start:end]).hexdigest(), info.get(b"private") == 1, size


# ---------------------------------------------------------------------------
# Per-target upkeep
# ---------------------------------------------------------------------------
def prepare(t):
    cats = t.call("torrents/categories")
    have = cats.get(CATEGORY) if isinstance(cats, dict) else None
    path = t.save_path or ""
    if have is None:
        t.call("torrents/createCategory", {"category": CATEGORY, "savePath": path})
        t.log("OK", f"created category {CATEGORY!r} -> {path or 'the default save path'}")
    elif t.save_path and (have.get("savePath") or "").rstrip("/") != t.save_path:
        t.call("torrents/editCategory", {"category": CATEGORY, "savePath": path})
        t.log("OK", f"repointed category {CATEGORY!r} -> {path}")
    if t.private_only or t.tuning:
        prefs = t.call("app/preferences")
        want = dict(t.tuning)
        if t.private_only:
            want.update({"dht": False, "pex": False, "lsd": False})
        drift = {k: v for k, v in want.items() if prefs.get(k) != v}
        if drift and DRY_RUN:
            t.log("PICK", "(dry run) would set " + ", ".join(
                f"{k} {prefs.get(k)} -> {v}" for k, v in drift.items()))
        elif drift:
            t.call("app/setPreferences", {"json": json.dumps(drift)})
            t.log("OK", "set " + ", ".join(f"{k} {prefs.get(k)} -> {v}" for k, v in drift.items())
                        + (" (DHT/PeX/LSD off: it serves only private torrents)"
                           if t.private_only and {"dht", "pex", "lsd"} & drift.keys() else ""))
    t.torrents = t.call("torrents/info")
    note_uploads(t)
    state = (t.call("sync/maindata?rid=0") or {}).get("server_state") or {}
    t.free = free_space(t, state)
    check_quota(t, state)
    if t.tunnel:

        rebind_listener(t, state.get("connection_status"))
        focus(t)


def focus(t):
    """Full speed for the FOCUS unfinished picks with the highest swarm
    demand and for every hand-off (each finished one frees seedbox disk);
    TRICKLE for the rest. Re-ranked every pass."""
    dl = [x for x in t.mine() if x["progress"] < 1]
    hand = [x for x in dl if HANDOFF_TAG in (x.get("tags") or "").split(", ")]
    races = sorted((x for x in dl if x not in hand), key=swarm_demand, reverse=True)
    want = {x["hash"]: 0 for x in hand + races[:FOCUS]}
    want.update({x["hash"]: TRICKLE for x in races[FOCUS:]})
    now = {x["hash"]: max(x.get("dl_limit") or 0, 0) for x in dl}
    change = {h: v for h, v in want.items() if now[h] != v}
    if not change:
        return
    names = {x["hash"]: f"{x['name'][:40]} ({swarm_demand(x):.2f})" for x in dl}
    lead = [names[h] for h, v in change.items() if v == 0]
    back = [names[h] for h, v in change.items() if v]
    if DRY_RUN:
        t.log("PICK", f"(dry run) would focus {lead or 'none'}, trickle {back or 'none'}")
        return
    for limit in {v for v in change.values()}:
        t.call("torrents/setDownloadLimit", {"hashes": "|".join(
            h for h, v in change.items() if v == limit), "limit": limit})
    t.log("OK", f"download focus (swarm demand): full speed {lead or 'unchanged'}; "
                f"trickle {TRICKLE // 1024} KiB/s {back or 'unchanged'}")


def rebind_listener(t, status):
    """Bounce the listen port after two firewalled passes: one alone can be a
    quiet spell, as the status flips to connected only once a peer dials in."""
    t.firewalled = t.firewalled + 1 if status == "firewalled" else 0
    if t.firewalled < 2:
        return
    t.firewalled = 0
    port = t.call("app/preferences")["listen_port"]
    if DRY_RUN:
        t.log("PICK", f"(dry run) would bounce listen port {port}: firewalled two passes running")
        return
    # Apart: qBittorrent applies listen changes on its event loop, and two
    # settings landing together collapse to the unchanged port, a no-op.
    t.call("app/setPreferences", {"json": json.dumps({"listen_port": port + 1})})
    time.sleep(3)
    t.call("app/setPreferences", {"json": json.dumps({"listen_port": port})})
    t.log("WARN", f"firewalled two passes running - bounced listen port {port} to re-open "
                  "its listeners (a VPN reconnect drops the tunnel's)")


def tracker_rows(t, h):
    """The torrent's real trackers (not the DHT/PeX/LSD rows)."""
    return [r for r in t.call(f"torrents/trackers?hash={h}") if not r["url"].startswith("** [")]


def registered(t, x):
    """True once a tracker accepts the torrent (a row reports Working). An
    empty `tracker` rules it out cheaply, but a non-empty one proves nothing:
    qBittorrent 5.1+ names a tracker there while it refuses the torrent."""
    return bool(x.get("tracker")) and any(r["status"] == 2 for r in tracker_rows(t, x["hash"]))


def drop_unregistered(t):
    """Picks every tracker calls unregistered: re-announced each pass, so one
    TorrentLeech registers late starts at once instead of at the client's next
    scheduled announce; deleted (with data) after UNREGISTERED_PASSES in a
    row, as one TorrentLeech deleted can neither download nor seed — it only
    holds disk that in-flight accounting reserves for it. A deleted torrent
    carries no seeding obligation."""
    gone, waiting = [], []
    for x in t.mine():
        key = (t.name, x["hash"])
        # A finished torrent registered once; an unfinished one is checked
        # whatever `tracker` says (see registered()).
        rows = [] if x.get("tracker") and x["progress"] >= 1 else tracker_rows(t, x["hash"])
        if not rows or not all(UNREGISTERED.search(r.get("msg") or "") for r in rows):
            unregistered.pop(key, None)
            continue
        unregistered[key] = unregistered.get(key, 0) + 1
        (gone if unregistered[key] >= UNREGISTERED_PASSES else waiting).append(x)
    if waiting and not DRY_RUN:
        t.call("torrents/reannounce", {"hashes": "|".join(x["hash"] for x in waiting)})
    if not gone:
        return
    if DRY_RUN:
        for x in gone:
            t.log("PICK", f"(dry run) would remove unregistered {x['name'][:70]}")
        return
    t.call("torrents/delete", {"hashes": "|".join(x["hash"] for x in gone), "deleteFiles": "true"})
    for x in gone:
        unregistered.pop((t.name, x["hash"]), None)
        t.log("REMOVE", f"{x['name'][:70]} — unregistered on the tracker (deleted there), "
                        f"{x['progress'] * 100:.0f}% downloaded, frees {gb(x['size'])}")
    t.torrents = [x for x in t.torrents if x not in gone]


class Reannouncer(threading.Thread):
    """Re-announces one seedbox's fresh autobrr grabs until the tracker
    registers them (see the docstring), on a session of its own."""
    boxes = []  # every box's re-announcer: a registration one sees is news to the rest

    def __init__(self, t):
        super().__init__(name=f"reannounce-{t.name}", daemon=True)
        self.t = copy.copy(t)
        self.t.headers = dict(t.headers)
        self.t.jar = http.cookiejar.CookieJar()
        self.t.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.t.jar))
        # A hung call stalls only this box's re-announces, and not for long.
        self.t.timeout = 15
        self.lock, self.wake, self.nudged = threading.Lock(), threading.Event(), set()
        self.waiting = {}  # hash -> {added, name, sent, last, slow}
        self.done = {}     # hash -> added_on, once registered
        self.first = True  # the first listing after a start only learns what is registered
        Reannouncer.boxes.append(self)

    def nudge(self, h):
        with self.lock:
            self.nudged.add(h)
        self.wake.set()

    def run(self):
        backoff, quiet_until = 0, 0
        while True:
            start = time.time()
            if not halted:  # a halted picker touches nothing
                try:
                    self.cycle()
                    backoff = 0
                except Exception as e:  # noqa: BLE001
                    # A timeout is the box stalling: the next cycle retries.
                    # Anything else backs off, as a refused login retried
                    # every few seconds would get the WebUI to ban our address.
                    stalled = isinstance(e, TimeoutError) or isinstance(
                        getattr(e, "reason", None), TimeoutError)
                    backoff = 0 if stalled else min(300, max(30, backoff * 2))
                    if start >= quiet_until:
                        self.t.log("WARN", f"re-announcer failed ({type(e).__name__}: {e}) - "
                                           f"retrying in {backoff or REANNOUNCE_EARLY:g}s")
                        quiet_until = start + 300
            self.wake.wait(max(0, start + (backoff or REANNOUNCE_EARLY) - time.time()))
            self.wake.clear()

    def cycle(self):
        t, now = self.t, time.time()
        rows = t.call(f"torrents/info?category={CATEGORY}&sort=added_on&reverse=true&limit=50")
        fresh = {x["hash"]: x for x in rows
                 if AUTOBRR_TAG in (x.get("tags") or "").split(", ")
                 and now - (x.get("added_on") or 0) < REANNOUNCE_LATE_WINDOW}
        with self.lock:
            nudged, self.nudged = self.nudged, set()
        due = []
        for h, x in fresh.items():
            if h in self.done:
                continue
            age = now - x["added_on"]
            if registered(t, x):
                self.done[h] = x["added_on"]
                w = self.waiting.pop(h, None)
                if not self.first:
                    sent = f", {w['sent']} re-announces" if w else ""
                    t.log("TRACKER", f"registered {age:.0f}s after the add{sent}: {x['name'][:70]}")
                    for other in Reannouncer.boxes:
                        if other is not self:
                            other.nudge(h)
                continue
            if STOPPED.search(x.get("state") or ""):
                continue
            w = self.waiting.setdefault(h, {"added": x["added_on"], "name": x["name"],
                                            "sent": 0, "last": 0, "slow": False})
            every = (REANNOUNCE_EARLY if age < REANNOUNCE_EARLY_WINDOW and not w["slow"]
                     else REANNOUNCE_LATE)
            # Half a cycle's slack, so a cycle that wakes a little early
            # does not skip a beat.
            if h in nudged or now - w["last"] >= every - REANNOUNCE_EARLY / 2:
                due.append(h)
        self.first = False
        if due and not DRY_RUN:
            t.call("torrents/reannounce", {"hashes": "|".join(due)})
            for h in due:
                self.waiting[h]["sent"] += 1
                self.waiting[h]["last"] = now
        for h, w in list(self.waiting.items()):
            if h in fresh:
                # The tracker's answer, every fifth re-announce.
                if h in due and w["sent"] % 5 == 1:
                    self.check(h, w)
                continue
            del self.waiting[h]
            mins = (now - w["added"]) / 60
            t.log("TRACKER", f"{w['name'][:70]}: " + (
                f"still unregistered {mins:.0f} min after the add, {w['sent']} re-announces - "
                "the passes' unregistered clean-up takes it from here"
                if now - w["added"] >= REANNOUNCE_LATE_WINDOW else
                f"removed {mins:.0f} min after the add, never registered "
                f"({w['sent']} re-announces)"))
        self.done = {h: a for h, a in self.done.items() if now - a < REANNOUNCE_LATE_WINDOW}

    def check(self, h, w):
        """A tracker asking us to slow down drops that grab to the late
        cadence."""
        msgs = [r.get("msg") or "" for r in tracker_rows(self.t, h)]
        if not w["slow"] and any(SLOW_DOWN.search(m) for m in msgs):
            w["slow"] = True
            self.t.log("WARN", f"the tracker asks us to slow down ({'; '.join(msgs)[:120]}) - "
                               f"re-announcing {w['name'][:60]} every {REANNOUNCE_LATE:.0f}s")


def check_quota(t, state):
    """Spent when our counter has reached the allowance AND the box has not
    moved faster than twice its throttle in the last 30 minutes: the host's
    own counter can lag ours, and racing a box it has not throttled is
    upload thrown away."""
    if not t.traffic_quota:
        return
    now = time.time()
    t.speeds = [(ts, v) for ts, v in t.speeds if now - ts < 1800]
    t.speeds.append((now, (state.get("up_info_speed") or 0) + (state.get("dl_info_speed") or 0)))
    t.traffic_used = ((state.get("alltime_ul") or 0) + (state.get("alltime_dl") or 0)
                      - t.traffic_base)
    fast = max(v for _, v in t.speeds) > 2 * t.throttle
    over = t.traffic_used >= t.traffic_quota and not fast
    if over != t.over_quota:
        t.log("WARN" if over else "OK",
              f"traffic {t.traffic_used / 1e12:.2f} of {t.traffic_quota / 1e12:.1f} TB "
              + ("and no faster than its throttle for 30 min: allowance spent - no more "
                 "races here until it resets" if over else
                 ("but still moving faster than its throttle: racing on" if fast
                  else "within the allowance - racing")))
    t.over_quota = over


def free_space(t, state=None):
    """Bytes free now: the filesystem's, or under a quota, the quota less what
    every torrent on the client has written so far."""
    if state is None:
        state = (t.call("sync/maindata?rid=0") or {}).get("server_state") or {}
    free = state.get("free_space_on_disk") or 0
    if t.disk:
        written = sum((x.get("size") or 0) - (x.get("amount_left") or 0) for x in t.torrents)
        free = min(free, t.disk - written)
    return free


def pending(t):
    """Bytes the client's unfinished torrents (all of them, not only picks)
    will still write."""
    return sum(x.get("amount_left") or 0 for x in t.torrents)


def verify(t, tor):
    """True when qBittorrent treats the torrent as private with DHT, PeX and
    LSD disabled; None while it has not listed those three yet (a torrent
    seconds old) — checked again next time. Any other state stops the torrent
    and halts the picker."""
    global halted
    props = t.call(f"torrents/properties?hash={tor['hash']}")
    rows = t.call(f"torrents/trackers?hash={tor['hash']}")
    peers = {r["url"]: r["status"] for r in rows if r["url"].startswith("** [")}
    leaks = [u for u, s in peers.items() if s != 0]
    # is_private (properties) or private (info) where the client reports one;
    # an older client that reports neither shows a private torrent by all
    # three peer sources disabled.
    if "is_private" in props:
        private = bool(props["is_private"])
    elif "private" in tor:
        private = bool(tor["private"])
    else:
        private = len(peers) == 3 and not leaks
    real = [r for r in rows if not r["url"].startswith("** [")]
    tracker = "; ".join(f"status={r['status']} {r.get('msg') or ''}".strip() for r in real) or "none"
    if private and len(peers) == 3 and not leaks:
        if (t.name, tor["hash"]) not in verified:
            t.log("OK", f"verified private: {tor['name'][:70]} — DHT/PeX/LSD disabled; "
                        f"tracker {tracker}")
        verified.add((t.name, tor["hash"]))
        return True
    if private and not leaks:
        t.log("OK", f"not yet verifiable: {tor['name'][:70]} lists {sorted(peers) or 'no'} "
                    f"peer sources so far - checked again next time")
        return None
    try:
        t.call("torrents/stop", {"hashes": tor["hash"]})
    except urllib.error.HTTPError:
        t.call("torrents/pause", {"hashes": tor["hash"]})
    halted = (f"[{t.name}] {tor['name'][:70]} is_private={private} peer sources={peers} — "
              f"stopped; picker halted until restart")
    log("ALERT", halted)
    ntfy("ratio-picker HALTED", halted, priority="urgent")
    return False


def stats(t):
    mine = t.mine()
    tl = [x for x in t.torrents if "torrentleech" in (x.get("tracker") or "") or x in mine]
    manual = [x for x in tl if x not in mine]
    t.log("STATS", f"picker: {len(mine)} torrents, {gb(sum(x['size'] for x in mine))}, "
                   f"disk free {gb(t.free)} (still to write {gb(pending(t))}, reserve "
                   f"{gb(t.min_free)}), {sum(x['state'] in DOWNLOADING for x in mine)} downloading, "
                   f"uploaded {gb(sum(x['uploaded'] for x in mine))}, "
                   f"up {sum(x['upspeed'] for x in mine) / 1048576:.1f} MiB/s, "
                   f"leechers {sum(x['num_leechs'] for x in mine)}"
                   + (f", traffic {t.traffic_used / 1e12:.2f}/{t.traffic_quota / 1e12:.1f} TB"
                      if t.traffic_quota else "") + " | TorrentLeech overall: "
                   f"up {gb(sum(x['uploaded'] for x in tl))}, down {gb(sum(x['downloaded'] for x in tl))} "
                   f"(hand-grabbed, possibly counted: {gb(sum(x['downloaded'] for x in manual))})")
    if t.rotate and SEEDBOX_EXPIRES and not HNR_EXEMPT:
        left = (datetime.fromisoformat(SEEDBOX_EXPIRES).replace(tzinfo=timezone.utc)
                - datetime.now(timezone.utc)).days
        under = [x for x in mine if x["ratio"] < ROTATE_MIN_RATIO]
        if left <= 5 and under:
            t.log("WARN", f"the box expires in {left} day(s) and {len(under)} torrents are under "
                          f"1:1 — seed them elsewhere first: "
                          + "; ".join(f"{x['name'][:40]} ({x['ratio']:.2f})" for x in under[:10]))
    counted = sum(x["downloaded"] for x in manual)
    total_up = sum(x["uploaded"] for x in tl)
    if counted > 6e9 and total_up / counted < 0.6:
        t.log("WARN", f"hand-grabbed TorrentLeech downloads total {gb(counted)} against "
                      f"{gb(total_up)} uploaded — near the site's 0.4 minimum ratio")


# ---------------------------------------------------------------------------
# Picking
# ---------------------------------------------------------------------------
def parse_date(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(timezone.utc)


def demand(r):
    return (r.get("leechers") or 0) / ((r.get("seeders") or 0) + 1)


def score(r, newest):
    """Demand, discounted by age: a release's upload happens in its first hours,
    while seeders are scarce, so a fresher one beats a busier but older one."""
    return demand(r) / (1 + age_h(r, newest) / 2)


def age_h(r, newest):
    return (newest - parse_date(r["publishDate"])).total_seconds() / 3600


def eligible(r, newest, loosest):
    """None when a release qualifies for at least one target (`loosest` holds
    the most permissive floors across them), else the reason it does not."""
    if "freeleech" not in (r.get("indexerFlags") or []):
        return "not freeleech"
    cats = [c.get("id", 0) for c in r.get("categories") or []]
    if not any(lo <= c <= hi for c in cats for lo, hi in ALLOWED_CATS):
        return "not Movies/TV"
    if r["size"] < MIN_SIZE:
        return "too small"
    if age_h(r, newest) > loosest["max_age_h"]:
        return "too old"
    if (r.get("leechers") or 0) < loosest["min_leechers"]:
        return "too few leechers"
    if (r.get("seeders") or 0) < MIN_SEEDERS:
        return "no seeder yet"
    if demand(r) < loosest["min_demand"]:
        return "low demand"
    return None


def swarm_demand(x):
    """A held torrent's demand now, on the scale of a release's: leechers per
    seeder across the swarm the tracker reports."""
    return (x.get("num_incomplete") or 0) / ((x.get("num_complete") or 0) + 1)


def met_minimum(x):
    """Which way a torrent met TorrentLeech's per-torrent minimum, else None:
    1:1, ROTATE_MIN_SEED_DAYS seeded, or home seeding a complete copy on — the
    obligation is the account's, not the client's."""
    if HNR_EXEMPT:
        return "H&R-exempt account"
    if x["ratio"] >= ROTATE_MIN_RATIO:
        return "past 1:1"
    if x.get("seeding_time", 0) >= ROTATE_MIN_SEED_DAYS * 86400:
        return f"seeded {x['seeding_time'] / 86400:.0f} days"
    if x["hash"] in seeded_home:
        return "home seeds it"
    return None


# Rotation ranks torrents by what they actually uploaded over this window:
# swarm demand alone evicted torrents still uploading megabytes a second.
UPLOAD_WINDOW = 1800
up_hist = {}  # (target, hash) -> [(time, uploaded bytes)], oldest first


def note_uploads(t):
    """Record every torrent's upload counter: each pass and gate check."""
    now = time.time()
    for x in t.torrents:
        h = up_hist.setdefault((t.name, x["hash"]), [])
        h.append((now, x.get("uploaded") or 0))
        # Keep one sample at or before the window's start.
        while len(h) > 2 and now - h[1][0] >= UPLOAD_WINDOW:
            h.pop(0)
    held = {x["hash"] for x in t.torrents}
    for k in [k for k in up_hist if k[0] == t.name and k[1] not in held]:
        del up_hist[k]


def recent_upload(t, x):
    """Bytes/s uploaded over the last UPLOAD_WINDOW, or over as much of it
    as has been seen; the current rate until ten minutes have been."""
    h = up_hist.get((t.name, x["hash"])) or []
    if len(h) < 2 or h[-1][0] - h[0][0] < 600:
        return x.get("upspeed") or 0
    return max(0, h[-1][1] - h[0][1]) / (h[-1][0] - h[0][0])


# Still earning: never evicted for a race. Idle: evictable whatever its
# swarm's demand — a swarm crowded with seedboxes keeps a high leecher count
# while our copy uploads nothing.
KEEP_UPLOAD = 1 * 1048576
IDLE_UPLOAD = 0.2 * 1048576


def idle(t, x):
    """Under IDLE_UPLOAD across a whole UPLOAD_WINDOW of history."""
    h = up_hist.get((t.name, x["hash"])) or []
    return (len(h) > 1 and h[-1][0] - h[0][0] >= UPLOAD_WINDOW
            and recent_upload(t, x) < IDLE_UPLOAD)


def make_room(t, need, slot, below=None):
    """Delete (with data) finished torrents that already met the per-torrent
    minimum (met_minimum), are not still earning (KEEP_UPLOAD) and, when
    `below` is given, whose swarm demand is under it or that sit idle — the
    least upload per GB of disk first (recent_upload) — until `need` bytes
    are free. Deletes nothing unless the whole amount can be freed."""
    cands = [x for x in t.mine() if x["progress"] >= 1 and x["hash"] not in slot["removed"]
             and met_minimum(x) and recent_upload(t, x) < KEEP_UPLOAD
             and (below is None or swarm_demand(x) < below or idle(t, x))]
    cands.sort(key=lambda x: (recent_upload(t, x) / max(x["size"], 1), swarm_demand(x)))
    gone, freed = [], 0
    for x in cands:
        if freed >= need:
            break
        gone.append(x)
        freed += x["size"]
    if freed < need:
        return False
    if DRY_RUN:
        for x in gone:
            t.log("PICK", f"(dry run) would remove {x['name'][:70]} — ratio {x['ratio']:.2f}, "
                          f"up {recent_upload(t, x) / 1048576:.2f} MiB/s (30 min), "
                          f"{gb(x['size'])}")
    else:
        t.call("torrents/delete", {"hashes": "|".join(x["hash"] for x in gone),
                                   "deleteFiles": "true"})
        for x in gone:
            t.log("REMOVE", f"{x['name'][:70]} — ratio {x['ratio']:.2f} ({met_minimum(x)}), swarm "
                            f"demand {swarm_demand(x):.2f}, up {recent_upload(t, x) / 1048576:.2f} "
                            f"MiB/s (30 min), frees {gb(x['size'])}")
    slot["removed"].update(x["hash"] for x in gone)
    slot["avail"] += freed
    if not DRY_RUN:
        t.torrents = [x for x in t.torrents if x["hash"] not in slot["removed"]]
        t.free += freed
    return True


def fetch_torrent(r):
    tid = None
    for field in ("infoUrl", "guid", "commentUrl"):
        m = re.search(r"torrentleech\.org/torrent/(\d+)", r.get(field) or "")
        if m:
            tid = m.group(1)
            break
    if TL_RSS_KEY and not placeholder(TL_RSS_KEY) and tid:
        url = f"https://www.torrentleech.org/rss/download/{tid}/{TL_RSS_KEY}/{tid}.torrent"
        for attempt in (1, 2):
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "ratio-picker"})
                with urllib.request.urlopen(req, timeout=60) as resp:
                    body = resp.read()
                if body[:1] == b"d":
                    return body
                log("WARN", f"TorrentLeech returned no .torrent for {tid} - via Prowlarr instead")
                break
            except (urllib.error.HTTPError, urllib.error.URLError, TimeoutError) as e:
                if attempt == 2:
                    log("WARN", f"TorrentLeech download of {tid} failed ({e}) - via Prowlarr instead")
                else:
                    time.sleep(10)
    return prowlarr(urllib.parse.urlparse(r["downloadUrl"])._replace(
        scheme="", netloc="").geturl(), raw=True)


def live_swarm(r, raw, h):
    """`r` with the tracker's own seeder and leecher counts, from a scrape of
    the .torrent's announce URL — read-only: it joins no swarm. TorrentLeech's
    listing lags a fresh release by minutes, in which seedboxes racing it
    from IRC turn 1 seeder into 60. `r` itself when the scrape fails."""
    ann = (bdecode(raw)[0].get(b"announce") or b"").decode(errors="replace")
    if "/announce" not in ann:
        return r
    url = (ann.replace("/announce", "/scrape", 1) + ("&" if "?" in ann else "?")
           + "info_hash=" + urllib.parse.quote(bytes.fromhex(h)))
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "ratio-picker"})
        with urllib.request.urlopen(req, timeout=20) as resp:
            st = (bdecode(resp.read())[0].get(b"files") or {}).get(bytes.fromhex(h))
    except (urllib.error.URLError, TimeoutError, ValueError, IndexError) as e:
        # Never the URL: it carries the passkey.
        log("WARN", f"scrape failed ({type(e).__name__}) - judging by the listing")
        return r
    if not st:
        return r
    return dict(r, seeders=st.get(b"complete", 0), leechers=st.get(b"incomplete", 0))


def search(indexer_id):
    # The newest page per category: TorrentLeech's mixed "latest" page is one
    # page of every category, mostly not Movies/TV. Two queries a pass.
    results, guids = [], set()
    for cat in (2000, 5000):
        for r in prowlarr(f"/api/v1/search?query=&indexerIds={indexer_id}"
                          f"&categories={cat}&type=search&limit=100") or []:
            if r["guid"] not in guids:
                guids.add(r["guid"])
                results.append(r)
    return results


def multipart(fields, file):
    boundary = uuid.uuid4().hex
    out = []
    for k, v in fields.items():
        out.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{k}"\r\n\r\n{v}\r\n'.encode())
    name, fname, data = file
    out.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"; '
               f'filename="{fname}"\r\nContent-Type: application/x-bittorrent\r\n\r\n'.encode()
               + data + b"\r\n")
    out.append(f"--{boundary}--\r\n".encode())
    return b"".join(out), f"multipart/form-data; boundary={boundary}"


def pick(targets, indexer_id, indexer_name, everyone=None):
    """`targets`: those reachable this pass. `everyone`: all of them — a
    target unreachable this pass still holds what it last listed, and a pick
    must not land a second copy of it on another of our clients."""
    room = {}
    for t in targets:
        # Hand-offs have their own cap (SEEDBOX_HANDOFF_MAX_ACTIVE).
        room[t.name] = {"active": sum(x["state"] in DOWNLOADING and HANDOFF_TAG not in
                                      (x.get("tags") or "").split(", ") for x in t.mine()),
                        # What the disk can still take, after in-flight downloads
                        # finish and the reserve is kept.
                        "avail": t.free - pending(t) - t.min_free,
                        "added": 0, "new": [], "removed": set()}
    for t in targets:
        short = -room[t.name]["avail"]
        if short > 0:
            if t.rotate and make_room(t, short, room[t.name]):
                continue
            t.log("WARN", f"inside its {gb(t.min_free)} disk reserve by {gb(short)}"
                          + (" and nothing has met the per-torrent minimum yet - nothing removed"
                             if t.rotate else " - no picks until space frees"))
    open_targets = [t for t in targets if room[t.name]["active"] < t.max_active
                    and not t.over_quota
                    and (t.rotate or room[t.name]["avail"] > MIN_SIZE)]
    if not open_targets:
        log("SKIP", "every target is at its active-download cap or out of disk - no pick: "
                    + "; ".join(f"{t.name} {room[t.name]['active']}/{t.max_active} downloading, "
                                f"{gb(max(room[t.name]['avail'], 0))} placeable" for t in targets))
        return

    results = search(indexer_id)
    if not results:
        log("WARN", f"{indexer_name} returned no releases")
        return
    newest = max(parse_date(r["publishDate"]) for r in results)
    loosest = {"max_age_h": max(t.max_age_h for t in open_targets),
               "min_leechers": min(t.min_leechers for t in open_targets),
               "min_demand": min(t.min_demand for t in open_targets)}
    reasons, ok = {}, []
    for r in results:
        why = eligible(r, newest, loosest)
        if why:
            reasons[why] = reasons.get(why, 0) + 1
        else:
            ok.append(r)
    ok.sort(key=lambda r: (score(r, newest), r.get("leechers") or 0), reverse=True)
    log("OK", f"{indexer_name}: {len(results)} releases, {len(ok)} eligible; rejected: "
              + (", ".join(f"{k} {v}" for k, v in sorted(reasons.items())) or "none"))

    have = {x["hash"] for t in (everyone or targets) for x in t.torrents}

    def fits(t, r, space=True, slots=True):
        slot = room[t.name]
        return (demand(r) >= t.min_demand and age_h(r, newest) <= t.max_age_h
                and (r.get("leechers") or 0) >= t.min_leechers
                and (not slots or (slot["added"] < t.max_adds
                                   and slot["active"] + slot["added"] < t.max_active))
                and (not space or r["size"] <= slot["avail"]))

    for r in ok:
        if r["guid"] in seen_guids:
            continue
        # The listing's counts filter cheaply; the live swarm decides.
        if not any(fits(t, r, space=False) for t in open_targets):
            continue
        raw = fetch_torrent(r)
        h, private, size = torrent_facts(raw)
        live = live_swarm(r, raw, h)
        desc = (f"{r['title'][:70]} — {gb(size)}, S={live.get('seeders')} "
                f"L={live.get('leechers')}, demand {demand(live):.1f}"
                + (f" (listed S={r.get('seeders')} L={r.get('leechers')})" if live is not r else ""))
        if not private:
            seen_guids.add(r["guid"])
            log("ALERT", f"{desc}: the .torrent has NO private flag - refused")
            ntfy("ratio-picker refused a torrent", f"{r['title']}: no private flag")
            continue
        if h in have:
            seen_guids.add(r["guid"])
            log("SKIP", f"{desc}: already on a target")
            continue
        # Against every target, not only those open this pass: a release one
        # of them would still want is judged again once it has room.
        if not any(fits(t, live, space=False, slots=False) for t in targets):
            seen_guids.add(r["guid"])
            log("SKIP", f"{desc}: its live swarm no longer qualifies")
            continue
        dest = next((t for t in open_targets if fits(t, live)), None)
        if dest is None:
            # A rotating target makes room for a release no target fits, by
            # evicting only torrents whose swarm demand is under half of it:
            # an eviction must raise the expected return, not just churn.
            dest = next((t for t in open_targets if t.rotate and fits(t, live, space=False)
                         and make_room(t, size - room[t.name]["avail"], room[t.name],
                                       below=demand(live) / 2)), None)
        if dest is None:
            continue  # out of slots or space: judged again next pass
        seen_guids.add(r["guid"])
        assert "freeleech" in r["indexerFlags"]
        slot = room[dest.name]
        if DRY_RUN:
            dest.log("PICK", f"(dry run) would add {desc}, private, {h}")
            slot["added"] += 1
            continue
        body, ctype = multipart({"category": CATEGORY, "tags": TAG, "autoTMM": "true"},
                                ("torrents", f"{h}.torrent", raw))
        res = dest.call("torrents/add", body, content_type=ctype)
        # "Ok." before WebAPI 2.15 (qBittorrent 5.2), a JSON count since.
        if not (res == "Ok." or (isinstance(res, dict) and res.get("success_count", 0) > 0)):
            dest.log("WARN", f"{desc}: qBittorrent did not add it ({res!r})")
            continue
        dest.log("ADD", f"{desc}, private, {h}")
        have.add(h)
        slot["added"] += 1
        slot["avail"] -= size
        slot["new"].append(h)
    if not ok:
        log("SKIP", "nothing eligible this pass")
    if any(room[t.name]["new"] for t in targets):
        # Catch a leak within seconds, not a pass later.
        time.sleep(20)
        for t in targets:
            if room[t.name]["new"]:
                for tor in t.call(f"torrents/info?hashes={'|'.join(room[t.name]['new'])}"):
                    verify(t, tor)


# One autobrr session for the picker's life: each login writes a session row
# (kept 30 days) to autobrr's SQLite, and on a busy disk that write stalls
# the announce autobrr is processing beside it.
_autobrr_op = None


def autobrr(path, method="GET", body=None):
    global _autobrr_op

    def send(p, m, b):
        req = urllib.request.Request(f"{AUTOBRR_URL}/api/{p}", method=m,
                                     data=json.dumps(b).encode() if b is not None else None,
                                     headers={"Content-Type": "application/json"})
        with _autobrr_op.open(req, timeout=30) as r:
            raw = r.read()
        return json.loads(raw) if raw else None

    def login():
        send("auth/login", "POST", {"username": AUTOBRR_USER, "password": AUTOBRR_PASSWORD,
                                    "remember_me": False})

    if _autobrr_op is None:
        _autobrr_op = urllib.request.build_opener(
            urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
        login()
    try:
        return send(path, method, body)
    except urllib.error.HTTPError as e:
        if e.code not in (401, 403):
            raise
        login()
        return send(path, method, body)


def autobrr_gate(t):
    """Enable this box's action on autobrr's shared filter only while the box
    can place a grab of AUTOBRR_NEED bytes."""
    if not AUTOBRR_URL or placeholder(AUTOBRR_PASSWORD):
        return
    placeable = t.free - pending(t) - t.min_free
    if placeable < AUTOBRR_NEED and t.rotate:
        # autobrr cannot say in advance what it will race, so only torrents
        # under half the demand the picker itself requires make way for it.
        make_room(t, AUTOBRR_NEED - placeable, {"removed": set(), "avail": 0},
                  below=t.min_demand / 2)
        placeable = t.free - pending(t) - t.min_free
    # A halted picker stops autobrr too: both feed the box it found leaking.
    want = placeable >= AUTOBRR_NEED and not halted and not t.over_quota
    try:
        a = next((x for x in autobrr("actions") or [] if x.get("name") == t.name), None)
        if a is None or bool(a.get("enabled")) == want:
            return
        if DRY_RUN:
            t.log("PICK", f"(dry run) would turn autobrr's action {'on' if want else 'off'}")
            return
        autobrr(f"actions/{a['id']}/toggleEnabled", "PATCH")
        t.log("OK", f"autobrr action {'ON' if want else 'OFF'}: {gb(max(placeable, 0))} placeable "
                    f"(needs {gb(AUTOBRR_NEED)})")
    except Exception as e:  # noqa: BLE001
        t.log("WARN", f"could not gate autobrr ({type(e).__name__}: {e})")


def still_freeleech(x, indexer_id):
    """True when TorrentLeech lists a freeleech release of exactly this
    torrent's size under its name: a download of it counts zero."""
    q = re.sub(r"[._]", " ", re.sub(r"\.(mkv|mp4|avi|iso|m2ts)$", "", x["name"], flags=re.I))
    found = prowlarr(f"/api/v1/search?query={urllib.parse.quote(q)}&indexerIds={indexer_id}"
                     "&type=search&limit=50") or []
    return any(r.get("size") == x["total_size"] and "freeleech" in (r.get("indexerFlags") or [])
               for r in found)


def ban(t, ip, why):
    prefs = t.call("app/preferences")
    banned = [b for b in (prefs.get("banned_IPs") or "").splitlines() if b.strip()]
    if ip in banned:
        return
    if DRY_RUN:
        t.log("PICK", f"(dry run) would ban {ip}: {why}")
        return
    t.call("app/setPreferences", {"json": json.dumps({"banned_IPs": "\n".join(banned + [ip])})})
    t.log("OK", f"banned {ip}: {why}")


def hand_off(src, dst, indexer_id):
    """Add to `dst` the quietest of `src`'s finished torrents still under the
    per-torrent minimum, while `src` has no room for an autobrr grab (or, five
    days before SEEDBOX_EXPIRES, every one of them). Never for an H&R-exempt
    account: nothing is under a minimum."""
    if HNR_EXEMPT:
        return
    expiring = bool(SEEDBOX_EXPIRES) and (
        datetime.fromisoformat(SEEDBOX_EXPIRES).replace(tzinfo=timezone.utc)
        - datetime.now(timezone.utc)).days <= 5
    if not expiring and src.free - pending(src) - src.min_free >= AUTOBRR_NEED:
        return
    at_dst = {x["hash"] for x in dst.torrents}
    cands = sorted((x for x in src.mine() if x["progress"] >= 1 and not met_minimum(x)
                    and x["hash"] not in at_dst and x["hash"] not in no_handoff
                    and (expiring or swarm_demand(x) < src.min_demand / 2)),
                   key=lambda x: (swarm_demand(x), x["upspeed"]))
    if not cands:
        return
    ban(dst, socket.gethostbyname(urllib.parse.urlparse(src.url).hostname),
        f"the {src.name}: hand-offs download from the swarm, never from our own box")
    active = sum(HANDOFF_TAG in (x.get("tags") or "").split(", ") and x["progress"] < 1
                 for x in dst.torrents)
    space = dst.free - pending(dst) - dst.min_free
    added = 0
    for x in cands:
        if added >= HANDOFF_PER_RUN or active + added >= HANDOFF_MAX_ACTIVE:
            break
        desc = (f"{x['name'][:70]} — {gb(x['total_size'])}, ratio {x['ratio']:.2f}, "
                f"swarm demand {swarm_demand(x):.2f}")
        if x["total_size"] > space:
            src.log("SKIP", f"hand-off {desc}: {dst.name} has {gb(max(space, 0))} placeable")
            continue
        if not still_freeleech(x, indexer_id):
            no_handoff.add(x["hash"])
            src.log("SKIP", f"hand-off {desc}: TorrentLeech lists no freeleech release of its "
                            f"size - {dst.name} would pay for it, so it seeds out its minimum here")
            continue
        raw = src.call(f"torrents/export?hash={x['hash']}", raw=True)
        h, private, size = torrent_facts(raw)
        if h != x["hash"] or not private:
            no_handoff.add(x["hash"])
            src.log("WARN", f"hand-off {desc}: exported .torrent is {h}, private={private} - refused")
            continue
        added += 1
        if DRY_RUN:
            src.log("PICK", f"(dry run) would hand off to {dst.name}: {desc}")
            continue
        body, ctype = multipart({"category": CATEGORY, "tags": f"{TAG},{HANDOFF_TAG}",
                                 "autoTMM": "true"}, ("torrents", f"{h}.torrent", raw))
        res = dst.call("torrents/add", body, content_type=ctype)
        if not (res == "Ok." or (isinstance(res, dict) and res.get("success_count", 0) > 0)):
            src.log("WARN", f"hand-off {desc}: {dst.name} did not add it ({res!r})")
            continue
        src.log("ADD", f"hand-off to {dst.name}: {desc}, private, {h}")
        space -= size


def keep_apart(live):
    """Every client bans every seedbox's addresses but its own; then each
    torrent two of our clients hold is checked for one of our addresses among
    its peers. A hit stops it everywhere but on one client and halts."""
    global halted
    ours = {ip: t.name for t in live for ip in t.ips}
    for t in live:
        for ip in sorted(ip for ip, name in ours.items() if name != t.name):
            ban(t, ip, f"{ours[ip]}: our clients never trade between themselves")
    holders = {}
    for t in live:
        for x in t.mine():
            holders.setdefault(x["hash"], []).append((t, x))
    for h, held in holders.items():
        if len(held) < 2:
            continue
        for t, x in held:
            peers = (t.call(f"sync/torrentPeers?hash={h}") or {}).get("peers") or {}
            hit = sorted({p.get("ip") for p in peers.values()} & (set(ours) - t.ips))
            if not hit:
                continue
            for other, _ in held[1:]:
                try:
                    other.call("torrents/stop", {"hashes": h})
                except urllib.error.HTTPError:
                    other.call("torrents/pause", {"hashes": h})
            halted = (f"[{t.name}] {x['name'][:60]} peers with our own "
                      f"{', '.join(ours[ip] for ip in hit)} ({', '.join(hit)}) — stopped on all "
                      f"but {held[0][0].name}; picker and autobrr halted until restart")
            log("ALERT", halted)
            ntfy("ratio-picker HALTED", halted, priority="urgent")
            return


def run_once(targets):
    global seeded_home
    open(HEARTBEAT, "w").close()
    live = []
    for t in targets:
        try:
            t.login()
            prepare(t)
            for tor in t.mine():
                if (t.name, tor["hash"]) not in verified:
                    verify(t, tor)
            drop_unregistered(t)
            stats(t)
            live.append(t)
        except Exception as e:  # noqa: BLE001
            t.log("WARN", f"unreachable this pass ({type(e).__name__}: {e})")
    if not halted and live:
        keep_apart(live)
    if halted:
        log("ALERT", f"halted: {halted}")
        for t in live:
            if t.rotate:
                autobrr_gate(t)  # turns its action off
        return
    if not live:
        raise RuntimeError("no target reachable")
    home = next((t for t in live if not t.rotate), None)
    seeded_home = {x["hash"] for x in (home.torrents if home else [])
                   if x["progress"] >= 1 and (home.name, x["hash"]) in verified}
    indexers = {i.get("name"): i for i in prowlarr("/api/v1/indexer") if i.get("enable")}
    name = next((n for n in INDEXERS if n in indexers), None)
    for t in live:
        if t.rotate:
            if home and name:
                try:
                    hand_off(t, home, indexers[name]["id"])
                except Exception as e:  # noqa: BLE001
                    t.log("WARN", f"hand-off failed this pass ({type(e).__name__}: {e})")
            autobrr_gate(t)
    if name is None:
        log("WARN", f"Prowlarr has none of {INDEXERS} enabled - nothing to pick from")
        return
    pick(live, indexers[name]["id"], name, everyone=targets)


def main():
    targets = targets_from_env()
    log("OK", f"start: dry_run={DRY_RUN} interval={INTERVAL / 60:.0f}m "
              f"seedbox_expires={SEEDBOX_EXPIRES or 'unset'} min_size={gb(MIN_SIZE)} "
              f"min_seeders={MIN_SEEDERS}; targets: "
              + "; ".join(f"{t.name} (max_active={t.max_active} max_adds={t.max_adds} "
                          f"disk_reserve={gb(t.min_free)} "
                          f"min_leechers={t.min_leechers} min_demand={t.min_demand} "
                          f"max_age={t.max_age_h}h"
                          f"{' rotating' if t.rotate else ''})" for t in targets))
    if "--once" not in sys.argv:
        for t in targets:
            if t.rotate:
                Reannouncer(t).start()
        log("OK", f"re-announcing fresh autobrr grabs every {REANNOUNCE_EARLY:g}s for "
                  f"{REANNOUNCE_EARLY_WINDOW / 60:g} min, then every {REANNOUNCE_LATE:g}s up to "
                  f"{REANNOUNCE_LATE_WINDOW / 60:g} min, on "
                  + ", ".join(t.name for t in targets if t.rotate))
    failures = 0
    while True:
        try:
            run_once(targets)
            failures = 0
        except Exception as e:  # noqa: BLE001
            failures += 1
            log("WARN", f"pass failed ({type(e).__name__}: {e}) - retrying next pass")
            if failures == 3:
                ntfy("ratio-picker failing", f"three passes in a row: {e}")
        if "--once" in sys.argv:
            return
        deadline = time.time() + INTERVAL
        while time.time() < deadline:
            time.sleep(max(0, min(GATE_INTERVAL, deadline - time.time())))
            for t in targets:
                if t.rotate:
                    try:
                        t.torrents = t.call("torrents/info")
                        note_uploads(t)
                        state = (t.call("sync/maindata?rid=0") or {}).get("server_state") or {}
                        t.free = free_space(t, state)
                        check_quota(t, state)
                        autobrr_gate(t)
                    except Exception as e:  # noqa: BLE001
                        t.log("WARN", f"gate check failed ({type(e).__name__}: {e})")


if __name__ == "__main__":
    main()
