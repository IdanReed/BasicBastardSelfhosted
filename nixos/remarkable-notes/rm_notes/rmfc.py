"""The one write path into rmfakecloud: its own web API.

Moving a document means rewriting its .metadata blob, its index and the root
index, then bumping the root generation — rmfakecloud's UpdateBlobDocument does
all of that under its generation check, and the tablet picks the change up on
its next sync. Doing it by hand in the blob store would race the tablet.

Over the loopback publish, never the Caddy vhost: no TLS to the host's own
port, and nothing about this path depends on the tailnet.
"""

from __future__ import annotations

import json
import urllib.error
import urllib.request


class RmfcError(Exception):
    pass


class Rmfc:
    def __init__(self, base_url: str, email: str, password: str, timeout: int = 30):
        self.base = base_url.rstrip("/")
        self.email = email
        self.password = password
        self.timeout = timeout
        self._token: str | None = None

    def _call(self, method: str, path: str, body: dict | None = None, auth: bool = True):
        headers = {"Content-Type": "application/json"}
        if auth:
            headers["Authorization"] = f"Bearer {self.token()}"
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method, headers=headers)
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                return resp.status, resp.read().decode("utf-8", "replace")
        except urllib.error.HTTPError as exc:
            raise RmfcError(f"{method} {path} returned {exc.code}: {exc.read()[:300]!r}") from None
        except urllib.error.URLError as exc:
            raise RmfcError(f"{method} {path}: {exc.reason}") from None

    def token(self) -> str:
        # The caller has already confirmed the account exists (Store.find_user):
        # against an EMPTY user store this same request would create an admin.
        if self._token is None:
            _, body = self._call(
                "POST",
                "/ui/api/login",
                {"email": self.email, "password": self.password},
                auth=False,
            )
            self._token = body.strip()
            if not self._token:
                raise RmfcError("login returned no token")
        return self._token

    def create_folder(self, name: str, parent_id: str = "") -> str:
        _, body = self._call("POST", "/ui/api/folders", {"name": name, "parentId": parent_id})
        try:
            return json.loads(body)["ID"]
        except (ValueError, KeyError):
            raise RmfcError(f"create folder: unexpected reply {body[:200]!r}") from None

    def move(self, doc_id: str, name: str, parent_id: str) -> None:
        # UpdateBlobDocument assigns name AND parent unconditionally: leaving
        # `name` out renames the document to "".
        self._call("PUT", "/ui/api/documents", {"documentId": doc_id, "name": name, "parentId": parent_id})
