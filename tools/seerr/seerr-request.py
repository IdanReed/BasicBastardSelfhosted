#!/usr/bin/env python3
"""Create Seerr requests from a CSV, unattended for every clean match.

Input columns (header names; extra columns are ignored):
  title            required. "Name (1999)" is split into title + year when no
                   `year` column exists (the jellyfin-media.csv shape).
  year             optional.
  tmdb_id          optional. When present it is used as-is (exact match).
  tmdb_type        optional: movie | tv. Or a `type` column: movie | show.
  slug             optional: the row's key in overrides (else "title (year)").

Per row:
  1. An override (overrides.csv in --out) wins: a TMDB id, or `skip`.
  2. Else a tmdb_id from the CSV is looked up directly.
  3. Else Seerr search: exactly one result of the right type whose
     normalised title matches and whose year is within 1. Anything else is
     NOT guessed — the row goes to unmatched.csv with its top candidates.
  4. Media Seerr already has (pending/processing/partially available/
     available, non-4K) is skipped; everything else is requested as non-4K,
     approved by the API key's admin, with --delay seconds between POSTs.

Outputs in --out: results.csv (every row's outcome) and unmatched.csv, which
has the overrides.csv columns: fill tmdb_id (and tmdb_type) or write `skip`,
save it as overrides.csv, and re-run. Re-runs are safe: anything already
requested is skipped.

Auth: SEERR_API_KEY, or fetched over ssh from the services VM's rendered env
(SEERR_VM, default idan@10.0.0.3; needs sudo there). SEERR_URL defaults to
https://seerr.svc.idanreed.com. Stdlib only.

USAGE
    seerr-request.py list.csv --out DIR [--dry-run] [--delay 20] [--limit N]
"""

import argparse
import csv
import json
import os
import re
import subprocess
import sys
import time
import unicodedata
import urllib.error
import urllib.parse
import urllib.request

# Seerr MediaStatus: 1 unknown, 2 pending, 3 processing, 4 partially
# available, 5 available, 6 blacklisted, 7 deleted.
HAVE = {2: "pending", 3: "processing", 4: "partially available", 5: "available"}
BLACKLISTED = 6
OVERRIDE_COLS = ["key", "tmdb_id", "tmdb_type", "title", "year", "reason", "candidates"]


def api_key():
    key = os.environ.get("SEERR_API_KEY")
    if key:
        return key
    vm = os.environ.get("SEERR_VM", "idan@10.0.0.3")
    remote = "sudo sh -c '. /run/stack-env/media.env; printf %s \"$SEERR_API_KEY\"'"
    key = subprocess.run(["ssh", "-o", "BatchMode=yes", vm, remote],
                         capture_output=True, text=True, check=True).stdout.strip()
    if not key or key.startswith("changeme"):
        sys.exit(f"no usable SEERR_API_KEY from {vm}")
    return key


class Seerr:
    def __init__(self, base, key):
        self.base = base.rstrip("/") + "/api/v1"
        self.key = key

    def call(self, path, body=None, tries=4):
        data = json.dumps(body).encode() if body is not None else None
        for attempt in range(tries):
            req = urllib.request.Request(
                self.base + path, data=data, method="POST" if data else "GET",
                headers={"X-Api-Key": self.key, "Content-Type": "application/json",
                         "Accept": "application/json"})
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    return r.status, json.loads(r.read() or b"null")
            except urllib.error.HTTPError as e:
                text = e.read().decode("utf-8", "replace")
                # 500 is also how Seerr answers an unknown TMDB id: no retry.
                if e.code in (429, 502, 503, 504) and attempt < tries - 1:
                    time.sleep(5 * (attempt + 1))
                    continue
                try:
                    return e.code, json.loads(text)
                except ValueError:
                    return e.code, {"message": text[:200]}
            except urllib.error.URLError:
                if attempt == tries - 1:
                    raise
                time.sleep(5 * (attempt + 1))

    def details(self, kind, tmdb_id):
        code, body = self.call(f"/{kind}/{tmdb_id}")
        return body if code == 200 and isinstance(body, dict) and body.get("id") else None

    def search(self, query):
        q = urllib.parse.quote(query, safe="")
        code, body = self.call(f"/search?query={q}&page=1")
        return body.get("results", []) if code == 200 and body else []

    def request(self, kind, tmdb_id):
        body = {"mediaType": kind, "mediaId": int(tmdb_id), "is4k": False}
        if kind == "tv":
            body["seasons"] = "all"
        return self.call("/request", body)


def norm(s):
    s = unicodedata.normalize("NFKD", s).encode("ascii", "ignore").decode()
    s = s.casefold().replace("&", " and ")
    s = re.sub(r"^(the|a|an) ", "", s.strip())
    return re.sub(r"[^a-z0-9]+", "", s)


def year_of(item):
    d = item.get("releaseDate") or item.get("firstAirDate") or ""
    return d[:4]


def name_of(item):
    return item.get("title") or item.get("name") or ""


def read_rows(path):
    with open(path, newline="", encoding="utf-8") as f:
        rows = list(csv.DictReader(f))
    for r in rows:
        title, year = (r.get("title") or "").strip(), (r.get("year") or "").strip()
        if not year:
            m = re.match(r"^(.*) \((\d{4})\)$", title)
            if m:
                title, year = m.group(1), m.group(2)
        kind = (r.get("tmdb_type") or r.get("type") or "movie").strip().lower()
        r["title"], r["year"] = title, year
        r["kind"] = "tv" if kind in ("tv", "show") else "movie"
        r["key"] = (r.get("slug") or "").strip() or (f"{title} ({year})" if year else title)
    return rows


def read_overrides(path):
    if not os.path.exists(path):
        return {}
    with open(path, newline="", encoding="utf-8") as f:
        return {r["key"]: r for r in csv.DictReader(f)
                if (r.get("tmdb_id") or "").strip()}


def resolve(seerr, row, overrides):
    """-> (kind, details) or (None, reason, candidates)."""
    ov = overrides.get(row["key"])
    if ov:
        tid = ov["tmdb_id"].strip()
        if tid.lower() == "skip":
            return None, "skipped by override", ""
        kind = "tv" if (ov.get("tmdb_type") or row["kind"]).strip().lower() in ("tv", "show") else "movie"
        d = seerr.details(kind, tid)
        return (kind, d) if d else (None, f"override {kind} {tid} not found in TMDB", "")

    tid = (row.get("tmdb_id") or "").strip()
    if tid:
        d = seerr.details(row["kind"], tid)
        if d:
            return row["kind"], d
        # fall through to search: a stale id is not a dead end

    results = [r for r in seerr.search(row["title"]) if r.get("mediaType") == row["kind"]]
    want = norm(row["title"])
    exact = [r for r in results if norm(name_of(r)) == want]
    if row["year"]:
        exact = [r for r in exact if year_of(r) and abs(int(year_of(r)) - int(row["year"])) <= 1]
    shown = exact + [r for r in results if r not in exact]
    cands = "; ".join(f"{r['id']}:{name_of(r)} ({year_of(r)})" for r in shown[:6])
    if len(exact) == 1:
        d = seerr.details(row["kind"], exact[0]["id"])
        if d:
            return row["kind"], d
    if not results:
        return None, "no search results", ""
    if not exact:
        return None, "no exact title/year match", cands
    return None, f"{len(exact)} equally good matches", cands


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("csv")
    ap.add_argument("--out", required=True, help="directory for results.csv, unmatched.csv, overrides.csv")
    ap.add_argument("--dry-run", action="store_true", help="resolve and report, request nothing")
    ap.add_argument("--delay", type=float, default=20, help="seconds between requests (each triggers an indexer search)")
    ap.add_argument("--limit", type=int, default=0, help="request at most N this run (0 = no limit)")
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)
    seerr = Seerr(os.environ.get("SEERR_URL", "https://seerr.svc.idanreed.com"), api_key())
    rows = read_rows(args.csv)
    overrides = read_overrides(os.path.join(args.out, "overrides.csv"))

    results, unmatched, made = [], [], 0
    counts = {}
    for i, row in enumerate(rows, 1):
        res = resolve(seerr, row, overrides)
        label = f"{row['title']} ({row['year']})" if row["year"] else row["title"]
        if res[0] is None:
            outcome, detail = ("skipped", res[1]) if res[1] == "skipped by override" else ("unmatched", res[1])
            if outcome == "unmatched":
                unmatched.append({"key": row["key"], "tmdb_id": "", "tmdb_type": row["kind"],
                                  "title": row["title"], "year": row["year"],
                                  "reason": res[1], "candidates": res[2]})
            tid = ""
        else:
            kind, d = res
            tid = d["id"]
            info = d.get("mediaInfo") or {}
            st = info.get("status")
            match = f"{name_of(d)} ({year_of(d)})"
            if st in HAVE:
                outcome, detail = "already", f"{HAVE[st]} — {match}"
            elif st == BLACKLISTED:
                outcome, detail = "unmatched", f"blacklisted in Seerr — {match}"
                unmatched.append({"key": row["key"], "tmdb_id": "", "tmdb_type": kind,
                                  "title": row["title"], "year": row["year"],
                                  "reason": detail, "candidates": f"{tid}:{match}"})
            elif args.dry_run:
                outcome, detail = "would-request", match
            elif args.limit and made >= args.limit:
                outcome, detail = "deferred", f"--limit reached — {match}"
            else:
                if made:
                    time.sleep(args.delay)
                code, body = seerr.request(kind, tid)
                made += 1
                if code in (200, 201):
                    outcome, detail = "requested", match
                elif code == 409:
                    outcome, detail = "already", f"request exists — {match}"
                else:
                    outcome, detail = "error", f"HTTP {code}: {(body or {}).get('message', '')} — {match}"
        counts[outcome] = counts.get(outcome, 0) + 1
        results.append({"key": row["key"], "title": row["title"], "year": row["year"],
                        "tmdb_id": tid, "outcome": outcome, "detail": detail})
        print(f"[{i}/{len(rows)}] {outcome:13} {label} — {detail}", flush=True)

    with open(os.path.join(args.out, "results.csv"), "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=["key", "title", "year", "tmdb_id", "outcome", "detail"])
        w.writeheader()
        w.writerows(results)
    with open(os.path.join(args.out, "unmatched.csv"), "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=OVERRIDE_COLS)
        w.writeheader()
        w.writerows(unmatched)

    print("summary: " + ", ".join(f"{k} {v}" for k, v in sorted(counts.items())), flush=True)
    if unmatched:
        print(f"{len(unmatched)} unmatched -> {args.out}/unmatched.csv "
              "(fill tmdb_id or `skip`, save as overrides.csv, re-run)", flush=True)
    sys.exit(1 if counts.get("error") else 0)


if __name__ == "__main__":
    main()
