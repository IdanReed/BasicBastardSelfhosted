#!/usr/bin/env python3
"""Export a Letterboxd list to CSV, with each film's TMDB id.

Every Letterboxd film page names its TMDB entry (`data-tmdb-id`,
`data-tmdb-type` on <body>), so the id is exact — no title matching. The CSV
feeds seerr-request.py.

USAGE
    letterboxd-list.py <list-url> [-o list.csv] [--delay 0.5]

Columns: rank, title, year, slug, tmdb_id, tmdb_type. tmdb_id is empty when the
film page names no TMDB entry; seerr-request.py then falls back to a search.
Stdlib only.
"""

import argparse
import csv
import html.parser
import re
import sys
import time
import urllib.error
import urllib.request

UA = "Mozilla/5.0 (X11; Linux x86_64; rv:131.0) Gecko/20100101 Firefox/131.0"
BASE = "https://letterboxd.com"


def fetch(url, tries=5):
    for attempt in range(tries):
        req = urllib.request.Request(url, headers={"User-Agent": UA})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                return r.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return None
            if e.code not in (429, 500, 502, 503, 504) or attempt == tries - 1:
                raise
        except urllib.error.URLError:
            if attempt == tries - 1:
                raise
        time.sleep(2 ** attempt * 2)


class PosterParser(html.parser.HTMLParser):
    """Collects the list's poster components: one per film, in list order."""

    def __init__(self):
        super().__init__()
        self.items = []

    def handle_starttag(self, tag, attrs):
        a = dict(attrs)
        if "data-item-slug" in a and "data-list-index" in a:
            self.items.append(a)


def list_items(list_url, delay):
    list_url = list_url.rstrip("/") + "/"
    items, page = [], 1
    while True:
        url = list_url if page == 1 else f"{list_url}page/{page}/"
        body = fetch(url)
        if body is None:
            break
        p = PosterParser()
        p.feed(body)
        if not p.items:
            break
        items.extend(p.items)
        print(f"list page {page}: {len(p.items)} films", file=sys.stderr)
        page += 1
        time.sleep(delay)
    return items


def split_name(name):
    """'Interstellar (2014)' -> ('Interstellar', '2014')."""
    m = re.match(r"^(.*) \((\d{4})\)$", name)
    return (m.group(1), m.group(2)) if m else (name, "")


def tmdb_of(slug):
    body = fetch(f"{BASE}/film/{slug}/") or ""
    tid = re.search(r'data-tmdb-id="(\d+)"', body)
    ttype = re.search(r'data-tmdb-type="(\w+)"', body)
    return (tid.group(1) if tid else "", ttype.group(1) if ttype else "")


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("list_url")
    ap.add_argument("-o", "--out", default="list.csv")
    ap.add_argument("--delay", type=float, default=0.5,
                    help="seconds between Letterboxd requests")
    args = ap.parse_args()

    items = list_items(args.list_url, args.delay)
    if not items:
        sys.exit(f"no films found at {args.list_url}")

    with open(args.out, "w", newline="", encoding="utf-8") as f:
        w = csv.writer(f)
        w.writerow(["rank", "title", "year", "slug", "tmdb_id", "tmdb_type"])
        for n, a in enumerate(items, 1):
            title, year = split_name(a.get("data-item-name", a["data-item-slug"]))
            tid, ttype = tmdb_of(a["data-item-slug"])
            w.writerow([a.get("data-list-index", n), title, year,
                        a["data-item-slug"], tid, ttype])
            print(f"{n:4} {title} ({year}) -> {ttype or '?'} {tid or '-'}",
                  file=sys.stderr)
            time.sleep(args.delay)
    print(f"wrote {len(items)} films to {args.out}", file=sys.stderr)


if __name__ == "__main__":
    main()
