#!/usr/bin/env python3
"""autobrr-init — declares autobrr's account, its TorrentLeech indexer and the
IRC network. autobrr only hears #tlannounces: what it does with an announce
(one filter whose webhook hands every announce to the ratio manager) is the
manager's autobrr driver's, and no box is ever an autobrr download client —
every add on every box is the manager's decision, through its guard.

Reconciled on every deploy over autobrr's REST API (the calls its web UI
makes):

  1. the account (onboarded once; the stack's idan password), and a session
  2. the TorrentLeech indexer with the RSS key, and its IRC network:
     irc.torrentleech.org:7021 (TLS), #tlannounces, nick TL_NICK, NickServ only
     when TL_NICKSERV_PASSWORD is set

Skipped while the RSS key or the nick is unset. Mutations log
"autobrr-init: CHANGE: ..."; a second run must log none but the credential
writes it cannot compare (masked on read). Stdlib only.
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


def main():
    if placeholder(RSS_KEY) or not NICK:
        log("OK: the TorrentLeech RSS key or the nick is still unset - nothing to declare")
        return
    if placeholder(PASSWORD):
        fatal("AUTOBRR_PASSWORD is unset")
    wait_up()
    session()
    indexer()
    ensure_irc()
    log("done")


if __name__ == "__main__":
    main()
