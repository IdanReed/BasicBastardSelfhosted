#!/bin/sh
# paperless-init — seeds the workflow that names and tags every new document
# with the LLM. Runs in python:3.13-alpine as a oneshot once paperless is
# healthy (which, with ai-defer.sh, means patched too).
#
# One workflow, "AI: name and tag": trigger Document Added from every source
# (the API default leaves out Web UI uploads) plus Manual, so existing
# documents can be run through it from the UI (select -> Actions -> Run
# workflow) — the way back for a job that gave up. Action Apply AI suggestions for
# title, tags, correspondent, document type and created date, creating missing
# tags/correspondents/types (the library starts empty) and overwriting (a
# consumed file already has a title — its filename — and a created date).
# Storage paths are left out: the action never creates one.
#
# Seeded ONCE by name: a workflow called that already exists is left exactly
# as it is, so tuning it in the UI sticks. Delete it in the UI to re-seed this
# shape on the next start. A run logs "paperless-init: CHANGE: ..." only when it
# creates it; a second run logs zero change lines.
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


# Matched here, not with a query filter: an unknown filter is silently ignored
# and would match every workflow.
existing = api("GET", "/api/workflows/?page_size=1000")["results"]
if any(w["name"].casefold() == NAME.casefold() for w in existing):
    print(f"paperless-init: workflow '{NAME}' present - no change")
    sys.exit(0)

workflow = api("POST", "/api/workflows/", {
    "name": NAME,
    "order": 0,
    "enabled": True,
    "triggers": [
        {
            "type": 2,  # Document Added
            "sources": [1, 2, 3, 4],  # consume folder, API, mail, web UI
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
PY
