#!/bin/sh
# paperless-init — seeds what the LLM paths need, over the API. Runs in
# python:3.13-alpine as a oneshot once paperless is healthy (which, with
# ai-defer.sh, means patched too).
#
# Tags `llm-ocr` (the text is the vision model's transcription) and
# `llm-ocr-pending` (a scan waiting for it), both with matching off so the
# classifier never assigns them. llm-ocr.py sets them; nothing else should.
#
# One workflow, "AI: name and tag": trigger Document Added from every source
# (the API default leaves out Web UI uploads) plus Manual, so existing
# documents can be run through it from the UI (select -> Actions -> Run
# workflow) — the way back for a job that gave up, and the way llm-ocr names
# a scan once it is transcribed. Action Apply AI suggestions for title, tags,
# correspondent, document type and created date, creating missing
# tags/correspondents/types (the library starts empty) and overwriting (a
# consumed file already has a title — its filename — and a created date).
# Storage paths are left out: the action never creates one.
#
# Seeded ONCE by name: a workflow called that already exists is left as it
# is, so tuning it in the UI sticks — except that its Document Added trigger
# always skips the two llm-ocr tags (added to whatever else it skips), or a
# scan would be named twice, the first time from Tesseract's text. Delete the
# workflow in the UI to re-seed this shape on the next start. A run logs
# "paperless-init: CHANGE: ..." only for what it changes; a second run logs
# zero change lines.
set -eu

exec python3 - <<'PY'
import base64
import json
import os
import sys
import urllib.error
import urllib.request

BASE = os.environ.get("PAPERLESS_INIT_URL", "http://paperless:8000")
NAME = "AI: name and tag"

missing = [k for k in ("PAPERLESS_ADMIN_USER", "PAPERLESS_ADMIN_PASSWORD")
           if not os.environ.get(k)]
if missing:
    sys.exit(f"paperless-init: FATAL: unset in .env: {', '.join(missing)} "
             f"(decrypt race?)")

cred = base64.b64encode(
    f"{os.environ['PAPERLESS_ADMIN_USER']}:"
    f"{os.environ['PAPERLESS_ADMIN_PASSWORD']}".encode()
).decode()
HEADERS = {
    "Authorization": f"Basic {cred}",
    "Accept": "application/json",
    "Content-Type": "application/json",
}


def api(method, path, body=None):
    req = urllib.request.Request(
        BASE + path,
        data=None if body is None else json.dumps(body).encode(),
        headers=HEADERS,
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            return json.load(resp)
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")[:500]
        sys.exit(f"paperless-init: FATAL: {method} {path} HTTP {e.code}: {detail}")


# A deploy's post_deploy restarts paperless, and compose re-runs this at once
# (depends_on restart: true does not wait for healthy again): wait for the API.
import time

for _ in range(60):
    try:
        urllib.request.urlopen(urllib.request.Request(BASE + "/api/", headers=HEADERS), timeout=10)
        break
    except urllib.error.HTTPError:
        break  # it answers
    except OSError:
        time.sleep(5)
else:
    sys.exit("paperless-init: FATAL: Paperless API unreachable for 5 minutes")

LLM_TAGS = ("llm-ocr", "llm-ocr-pending")


def all_rows(kind):
    return api("GET", f"/api/{kind}/?page_size=1000")["results"]


# Matched here, not with a query filter: an unknown filter is silently ignored
# and would match every row.
def by_name(rows, name):
    return next((r for r in rows if r["name"].casefold() == name.casefold()), None)


tags = all_rows("tags")
tag_ids = []
for name in LLM_TAGS:
    tag = by_name(tags, name)
    if tag is None:
        tag = api("POST", "/api/tags/", {
            "name": name,
            "matching_algorithm": 0,  # none: only llm-ocr.py assigns it
            "is_inbox_tag": False,
        })
        print(f"paperless-init: CHANGE: created tag '{name}' (id {tag['id']})")
    tag_ids.append(tag["id"])

workflow = by_name(all_rows("workflows"), NAME)
if workflow is None:
    workflow = api("POST", "/api/workflows/", {
        "name": NAME,
        "order": 0,
        "enabled": True,
        "triggers": [
            {
                "type": 2,  # Document Added
                "sources": [1, 2, 3, 4],  # consume folder, API, mail, web UI
                "filter_has_not_tags": tag_ids,
            },
            {"type": 5},  # Manual
        ],
        "actions": [{
            "type": 8,  # Apply AI suggestions
            "ai_suggestion_fields": [
                "title", "tags", "correspondent", "document_type", "created",
            ],
            "ai_create_missing": True,
            "ai_overwrite_existing": True,
        }],
    })
    print(f"paperless-init: CHANGE: created workflow '{NAME}' (id {workflow['id']})")
else:
    triggers, changed = [], False
    for trigger in workflow["triggers"]:
        if trigger["type"] == 2 and not set(tag_ids) <= set(trigger["filter_has_not_tags"]):
            trigger = {**trigger, "filter_has_not_tags": sorted(
                set(trigger["filter_has_not_tags"]) | set(tag_ids))}
            changed = True
        triggers.append(trigger)
    if changed:
        api("PATCH", f"/api/workflows/{workflow['id']}/", {"triggers": triggers})
        print(f"paperless-init: CHANGE: workflow '{NAME}' now skips {list(LLM_TAGS)} "
              f"on Document Added")
    else:
        print(f"paperless-init: workflow '{NAME}' present - no change")
PY
