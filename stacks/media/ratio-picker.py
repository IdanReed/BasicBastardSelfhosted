#!/usr/bin/env python3
"""ratio-picker — builds TorrentLeech ratio from fresh, in-demand freeleech
releases, and seeds them forever.

Every RATIO_INTERVAL_MINUTES:
  1. Verifies every torrent it added: the .torrent's private flag, and qBittorrent
     reporting DHT, PeX and LSD disabled for it (status 0). Any failure stops
     that torrent, alerts ntfy and HALTS all further picking until restarted —
     TorrentLeech bans clients that leak private torrents to DHT/PeX/LSD.
  2. Logs a STATS line: the picker's torrents (count, size, uploaded, ratio,
     upload rate), and every TorrentLeech torrent's totals, including ones an
     arr grabbed by hand.
  3. Picks. Hard rules, never configurable: freeleech only (downloads count
     zero), Movies/TV categories only, the .torrent must carry the private flag.
     Tunables: age relative to the feed's newest release (TorrentLeech's clock
     runs ahead of ours, so absolute ages are useless), leechers, demand
     (leechers per seeder), size, a total size budget, and how many of its
     torrents may download at once.

Torrents go to qBittorrent's `ratio` category, saved under
/data/downloads/ratio: no arr imports them, probe-downloads skips them, ClamAV
still scans them. The picker never removes a torrent: seeding has no ratio or
time limit (media-init's QBIT_LIMITS), which rules out a hit-and-run.

RATIO_DRY_RUN=true logs every decision and adds nothing. Logs are one line per
event, `ratio-picker: LEVEL: ...`, LEVEL in OK, PICK, ADD, SKIP, STATS, WARN,
ALERT. Stdlib only.
"""

import hashlib
import http.cookiejar
import json
import os
import sys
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
PROWLARR_KEY = os.environ["PROWLARR_API_KEY"]
QBIT = os.environ.get("QBIT_URL", "http://gluetun:8080").rstrip("/")
QBIT_USER = os.environ["QBIT_WEBUI_USER"]
QBIT_PASS = os.environ["QBIT_WEBUI_PASSWORD"]
NTFY_URL = os.environ.get("NTFY_URL", "http://ntfy/media")
INDEXER = os.environ.get("RATIO_INDEXER", "TorrentLeech")

DRY_RUN = env_bool("RATIO_DRY_RUN", True)
INTERVAL = env_num("RATIO_INTERVAL_MINUTES", 20) * 60
MAX_ADDS = env_num("RATIO_MAX_ADDS_PER_RUN", 1, int)
MAX_ACTIVE = env_num("RATIO_MAX_ACTIVE_DOWNLOADS", 2, int)
MAX_TOTAL = env_num("RATIO_MAX_TOTAL_GB", 60) * 1e9
MIN_SIZE = env_num("RATIO_MIN_TORRENT_GB", 0.3) * 1e9
MAX_SIZE = env_num("RATIO_MAX_TORRENT_GB", 20) * 1e9
MIN_LEECHERS = env_num("RATIO_MIN_LEECHERS", 5, int)
MIN_SEEDERS = env_num("RATIO_MIN_SEEDERS", 1, int)
MIN_DEMAND = env_num("RATIO_MIN_DEMAND", 1.0)
MAX_AGE_H = env_num("RATIO_MAX_AGE_HOURS", 6)

CATEGORY = "ratio"
SAVE_PATH = "/data/downloads/ratio"
TAG = "ratio-picker"
# Newznab: 2000-2999 Movies, 5000-5999 TV. Indexer-specific ids (100000+) are
# ignored; every TorrentLeech release also carries a standard one.
ALLOWED_CATS = ((2000, 2999), (5000, 5999))
HEARTBEAT = "/tmp/ratio-picker-alive"
DOWNLOADING = {"downloading", "metaDL", "forcedMetaDL", "stalledDL", "queuedDL",
               "forcedDL", "checkingDL", "allocating"}

halted = None          # reason string once a private-flag check fails
verified = set()       # hashes whose private status has been confirmed
seen_guids = set()     # releases already judged, to fetch each .torrent once


def log(level, msg):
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


# ---------------------------------------------------------------------------
# HTTP clients
# ---------------------------------------------------------------------------
def prowlarr(path, raw=False, timeout=120, tries=3):
    """GET from Prowlarr, retried: it answers 400 when a search hit its own
    SQLite lock ("database is locked"), which clears in seconds."""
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
            log("WARN", f"Prowlarr {shown} failed ({e} {detail}".strip()
                        + f") - retry {attempt}/{tries - 1} in 15s")
            time.sleep(15)


class Qbit:
    def __init__(self):
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def login(self):
        # Success is a session cookie — SID before 5.x, QBT_SID_<port> since,
        # with an empty 204 body; a wrong password is a 200 saying "Fails.".
        data = urllib.parse.urlencode({"username": QBIT_USER, "password": QBIT_PASS}).encode()
        req = urllib.request.Request(f"{QBIT}/api/v2/auth/login", data=data,
                                     headers={"Referer": QBIT})
        with self.opener.open(req, timeout=30) as r:
            body = r.read().strip()
        if body == b"Fails." or not any("SID" in c.name for c in self.jar):
            raise RuntimeError(f"qBittorrent refused the WebUI login ({body[:40]!r})")

    def call(self, path, data=None, content_type=None, retry=True):
        headers = {"Referer": QBIT}
        payload = data
        if content_type:
            headers["Content-Type"] = content_type
        elif data is not None:
            payload = urllib.parse.urlencode(data).encode()
        req = urllib.request.Request(f"{QBIT}/api/v2/{path}", data=payload, headers=headers)
        try:
            with self.opener.open(req, timeout=60) as r:
                body = r.read()
        except urllib.error.HTTPError as e:
            if e.code == 403 and retry:
                self.login()
                return self.call(path, data, content_type, retry=False)
            raise
        try:
            return json.loads(body)
        except ValueError:
            return body.decode(errors="replace").strip()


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
# One pass
# ---------------------------------------------------------------------------
def ensure_category(qb):
    cats = qb.call("torrents/categories")
    have = cats.get(CATEGORY) if isinstance(cats, dict) else None
    if have is None:
        qb.call("torrents/createCategory", {"category": CATEGORY, "savePath": SAVE_PATH})
        log("OK", f"created qBittorrent category {CATEGORY!r} -> {SAVE_PATH}")
    elif (have.get("savePath") or "").rstrip("/") != SAVE_PATH:
        qb.call("torrents/editCategory", {"category": CATEGORY, "savePath": SAVE_PATH})
        log("OK", f"repointed qBittorrent category {CATEGORY!r} -> {SAVE_PATH}")


def verify(qb, t):
    """True when qBittorrent treats the torrent as private with DHT, PeX and
    LSD disabled; None while it has not listed those three yet (a torrent
    seconds old) — checked again next time. Any other state stops the torrent
    and halts the picker."""
    global halted
    props = qb.call(f"torrents/properties?hash={t['hash']}")
    rows = qb.call(f"torrents/trackers?hash={t['hash']}")
    peers = {r["url"]: r["status"] for r in rows if r["url"].startswith("** [")}
    leaks = [u for u, s in peers.items() if s != 0]
    private = bool(props.get("is_private", t.get("private")))
    real = [r for r in rows if not r["url"].startswith("** [")]
    tracker = "; ".join(f"status={r['status']} {r.get('msg') or ''}".strip() for r in real) or "none"
    if private and len(peers) == 3 and not leaks:
        if t["hash"] not in verified:
            log("OK", f"verified private: {t['name'][:70]} — DHT/PeX/LSD disabled; "
                      f"tracker {tracker}")
        verified.add(t["hash"])
        return True
    if private and not leaks:
        log("OK", f"not yet verifiable: {t['name'][:70]} lists {sorted(peers) or 'no'} "
                  f"peer sources so far - checked again next time")
        return None
    try:
        qb.call("torrents/stop", {"hashes": t["hash"]})
    except urllib.error.HTTPError:
        qb.call("torrents/pause", {"hashes": t["hash"]})
    halted = (f"{t['name'][:70]} is_private={private} peer sources={peers} — stopped; "
              f"picker halted until restart")
    log("ALERT", halted)
    ntfy("ratio-picker HALTED", halted, priority="urgent")
    return False


def stats(torrents):
    mine = [t for t in torrents if TAG in (t.get("tags") or "").split(", ")]
    tl = [t for t in torrents if "torrentleech" in (t.get("tracker") or "") or t in mine]
    manual = [t for t in tl if t not in mine]
    up = sum(t["uploaded"] for t in mine)
    log("STATS", f"picker: {len(mine)} torrents, {gb(sum(t['size'] for t in mine))}, "
                 f"{sum(t['state'] in DOWNLOADING for t in mine)} downloading, "
                 f"uploaded {gb(up)}, upload {sum(t['upspeed'] for t in mine) / 1048576:.1f} MiB/s, "
                 f"leechers {sum(t['num_leechs'] for t in mine)} | "
                 f"all TorrentLeech: {len(tl)} torrents, up {gb(sum(t['uploaded'] for t in tl))}, "
                 f"down {gb(sum(t['downloaded'] for t in tl))} "
                 f"(of which non-picker, possibly counted: {gb(sum(t['downloaded'] for t in manual))})")
    counted = sum(t["downloaded"] for t in manual)
    total_up = sum(t["uploaded"] for t in tl)
    if counted > 6e9 and total_up / counted < 0.6:
        log("WARN", f"hand-grabbed TorrentLeech downloads total {gb(counted)} against "
                    f"{gb(total_up)} uploaded — near the site's 0.4 minimum ratio")
    return mine


def eligible(r, newest):
    """None when a release qualifies, else the reason it does not."""
    if "freeleech" not in (r.get("indexerFlags") or []):
        return "not freeleech"
    cats = [c.get("id", 0) for c in r.get("categories") or []]
    if not any(lo <= c <= hi for c in cats for lo, hi in ALLOWED_CATS):
        return "not Movies/TV"
    if not MIN_SIZE <= r["size"] <= MAX_SIZE:
        return "size"
    age_h = (newest - parse_date(r["publishDate"])).total_seconds() / 3600
    if age_h > MAX_AGE_H:
        return "too old"
    if (r.get("leechers") or 0) < MIN_LEECHERS:
        return "too few leechers"
    if (r.get("seeders") or 0) < MIN_SEEDERS:
        return "no seeder yet"
    if demand(r) < MIN_DEMAND:
        return "low demand"
    return None


def demand(r):
    return (r.get("leechers") or 0) / ((r.get("seeders") or 0) + 1)


def parse_date(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00")).astimezone(timezone.utc)


def pick(qb, mine, indexer_id):
    active = sum(t["state"] in DOWNLOADING for t in mine)
    used = sum(t["size"] for t in mine)
    if active >= MAX_ACTIVE:
        log("SKIP", f"{active} picker torrents still downloading (limit {MAX_ACTIVE}) - no pick")
        return
    if used >= MAX_TOTAL:
        log("SKIP", f"budget full: {gb(used)} of {gb(MAX_TOTAL)} - no pick")
        return

    # The newest page per category: TorrentLeech's mixed "latest" page is one
    # page of every category, mostly not Movies/TV. Two queries a pass.
    results, guids = [], set()
    for cat in (2000, 5000):
        for r in prowlarr(f"/api/v1/search?query=&indexerIds={indexer_id}"
                          f"&categories={cat}&type=search&limit=100") or []:
            if r["guid"] not in guids:
                guids.add(r["guid"])
                results.append(r)
    if not results:
        log("WARN", f"{INDEXER} returned no releases")
        return
    newest = max(parse_date(r["publishDate"]) for r in results)
    reasons, ok = {}, []
    for r in results:
        why = eligible(r, newest)
        if why:
            reasons[why] = reasons.get(why, 0) + 1
        else:
            ok.append(r)
    ok.sort(key=lambda r: (demand(r), r.get("leechers") or 0), reverse=True)
    log("OK", f"{len(results)} releases, {len(ok)} eligible; rejected: "
              + (", ".join(f"{k} {v}" for k, v in sorted(reasons.items())) or "none"))

    hashes = {t["hash"] for t in qb.call("torrents/info")}
    added, new = 0, []
    for r in ok:
        if added >= MAX_ADDS or active + added >= MAX_ACTIVE:
            break
        if used + r["size"] > MAX_TOTAL:
            log("SKIP", f"{r['title'][:70]} would exceed the {gb(MAX_TOTAL)} budget")
            continue
        desc = (f"{r['title'][:70]} — {gb(r['size'])}, S={r.get('seeders')} "
                f"L={r.get('leechers')}, demand {demand(r):.1f}")
        if r["guid"] in seen_guids:
            continue
        seen_guids.add(r["guid"])
        raw = prowlarr(urllib.parse.urlparse(r["downloadUrl"])._replace(
            scheme="", netloc="").geturl(), raw=True)
        h, private, size = torrent_facts(raw)
        if not private:
            log("ALERT", f"{desc}: the .torrent has NO private flag - refused")
            ntfy("ratio-picker refused a torrent", f"{r['title']}: no private flag")
            continue
        if h in hashes:
            log("SKIP", f"{desc}: already in qBittorrent")
            continue
        assert "freeleech" in r["indexerFlags"]
        if DRY_RUN:
            log("PICK", f"(dry run) would add {desc}, private, {h}")
            added += 1
            continue
        body, ctype = multipart({"category": CATEGORY, "tags": TAG, "autoTMM": "true"},
                                ("torrents", f"{h}.torrent", raw))
        res = qb.call("torrents/add", body, content_type=ctype)
        # "Ok." before WebAPI 2.15 (qBittorrent 5.2), a JSON count since.
        ok_add = res == "Ok." or (isinstance(res, dict) and res.get("success_count", 0) > 0)
        if not ok_add:
            log("WARN", f"{desc}: qBittorrent did not add it ({res!r})")
            continue
        log("ADD", f"{desc}, private, {h}")
        new.append(h)
        used += size
        added += 1
    if not ok:
        log("SKIP", "nothing eligible this pass")
    if new:
        # Catch a leak within seconds, not a pass later.
        time.sleep(20)
        for t in qb.call(f"torrents/info?hashes={'|'.join(new)}"):
            verify(qb, t)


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


def run_once(qb):
    open(HEARTBEAT, "w").close()
    ensure_category(qb)
    torrents = qb.call("torrents/info")
    for t in torrents:
        if TAG in (t.get("tags") or "").split(", ") and t["hash"] not in verified:
            verify(qb, t)
    mine = stats(torrents)
    if halted:
        log("ALERT", f"halted: {halted}")
        return
    indexers = prowlarr("/api/v1/indexer")
    idx = next((i for i in indexers if i.get("name") == INDEXER), None)
    if idx is None or not idx.get("enable"):
        log("WARN", f"Prowlarr has no enabled {INDEXER!r} indexer - nothing to pick from")
        return
    pick(qb, mine, idx["id"])


def main():
    log("OK", f"start: dry_run={DRY_RUN} interval={INTERVAL / 60:.0f}m max_adds={MAX_ADDS} "
              f"max_active={MAX_ACTIVE} budget={gb(MAX_TOTAL)} size={gb(MIN_SIZE)}..{gb(MAX_SIZE)} "
              f"min_leechers={MIN_LEECHERS} min_seeders={MIN_SEEDERS} min_demand={MIN_DEMAND} "
              f"max_age={MAX_AGE_H}h")
    qb = Qbit()
    failures = 0
    while True:
        try:
            qb.login()
            run_once(qb)
            failures = 0
        except Exception as e:  # noqa: BLE001
            failures += 1
            log("WARN", f"pass failed ({type(e).__name__}: {e}) - retrying next pass")
            if failures == 3:
                ntfy("ratio-picker failing", f"three passes in a row: {e}")
        time.sleep(INTERVAL)


if __name__ == "__main__":
    if "--once" in sys.argv:
        qb = Qbit()
        qb.login()
        run_once(qb)
    else:
        main()
