"""Read-only access to rmfakecloud's sync15 blob store.

rmfakecloud 0.0.31 (internal/storage/fs) keeps one directory per user:

    <data>/users/<user id>/.userprofile      the account (YAML)
    <data>/users/<user id>/sync/root         the root index's hash, as text
    <data>/users/<user id>/sync/<hash>       every other blob, named by hash

An index blob is a schema line ("3" or "4"), for "4" a summary line
("0:.:<count>:<size>"), then one `hash:type:name:subfiles:size` line per entry.
The root index lists documents by UUID; a document's index lists its files:
<id>.metadata, <id>.content, <id>/<page>.rm and so on. File blobs are named by
the sha256 of their bytes, and every file read here checks that.

Nothing in this module writes. A write into this tree corrupts the sync state
and reaches the tablet on its next sync; moves go through rmfakecloud's own API
(rmfc.py).
"""

from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from pathlib import Path

TRASH = "trash"
COLLECTION = "CollectionType"

HEX64 = re.compile(r"[0-9a-f]{64}")

# rmfakecloud's emailWhiteList, character for character. `@-_` is a RANGE
# (0x40-0x5F) in RE2 and in Python alike, which is why `+` and `-` vanish.
_EMAIL_STRIP = re.compile(r"[^a-zA-Z0-9.@-_]+")


class StoreError(Exception):
    pass


class NoAccount(StoreError):
    """rmfakecloud has no account at all yet: not provisioned, not an error."""


def sanitize_email(email: str) -> str:
    return _EMAIL_STRIP.sub("", email)


@dataclass(frozen=True)
class Entry:
    hash: str
    type: str
    name: str
    subfiles: int
    size: int


def parse_index(data: bytes) -> list[Entry]:
    lines = data.decode("utf-8").split("\n")
    schema, body = lines[0].strip(), lines[1:]
    expected = None
    if schema == "4":
        summary = body[0].split(":") if body else []
        if len(summary) != 4:
            raise StoreError(f"bad schema-4 summary line {body[:1]!r}")
        expected, body = int(summary[2]), body[1:]
    elif schema != "3":
        raise StoreError(f"unknown index schema {schema!r}")

    entries = []
    for line in body:
        if not line.strip():
            continue
        parts = line.split(":")
        if len(parts) != 5:
            raise StoreError(f"bad index line {line!r}")
        h, kind, name, subfiles, size = parts
        entries.append(Entry(h, kind, name, int(subfiles), int(size)))
    if expected is not None and expected != len(entries):
        raise StoreError(f"index has {len(entries)} entries, its summary says {expected}")
    return entries


def _deleted(page: dict) -> bool:
    flag = page.get("deleted")
    return bool(flag.get("value")) if isinstance(flag, dict) else bool(flag)


@dataclass
class Doc:
    id: str
    hash: str
    files: dict[str, Entry]
    metadata: dict
    content: dict

    @property
    def name(self) -> str:
        return self.metadata.get("visibleName") or self.id

    @property
    def parent(self) -> str:
        return self.metadata.get("parent") or ""

    @property
    def is_folder(self) -> bool:
        return self.metadata.get("type") == COLLECTION

    @property
    def deleted(self) -> bool:
        return bool(self.metadata.get("deleted"))

    @property
    def file_type(self) -> str:
        return self.content.get("fileType") or ""

    @property
    def last_modified_ms(self) -> int:
        try:
            return int(self.metadata.get("lastModified") or 0)
        except ValueError:
            return 0

    def page_ids(self) -> list[str]:
        """Pages in reading order. Firmware 3.x keeps them in cPages, ordered by
        a fractional index; older content files have a plain `pages` list."""
        cpages = self.content.get("cPages")
        if isinstance(cpages, dict) and isinstance(cpages.get("pages"), list):
            live = [
                p
                for p in cpages["pages"]
                if isinstance(p, dict) and isinstance(p.get("id"), str) and not _deleted(p)
            ]
            live.sort(key=lambda p: (str((p.get("idx") or {}).get("value", "")), p["id"]))
            return [p["id"] for p in live]
        pages = self.content.get("pages")
        if isinstance(pages, list) and pages:
            return [p for p in pages if isinstance(p, str)]
        # No page list at all: fall back to the page files themselves.
        prefix = f"{self.id}/"
        return sorted(
            n[len(prefix) : -len(".rm")]
            for n in self.files
            if n.startswith(prefix) and n.endswith(".rm")
        )

    def page_entry(self, page_id: str) -> Entry | None:
        return self.files.get(f"{self.id}/{page_id}.rm")

    def content_key(self) -> str:
        """What the pages say, and nothing else: metadata (name, parent,
        lastOpened) is excluded, so opening or moving a notebook does not look
        like an edit."""
        h = hashlib.sha256()
        h.update(f"type:{self.file_type}\n".encode())
        for page_id in self.page_ids():
            entry = self.page_entry(page_id)
            h.update(f"page:{page_id}:{entry.hash if entry else '-'}\n".encode())
        for name in sorted(self.files):
            if name.endswith((".pdf", ".epub")):
                h.update(f"payload:{name}:{self.files[name].hash}\n".encode())
        return h.hexdigest()


class Store:
    def __init__(self, data_dir: Path, user_id: str):
        self.user_dir = Path(data_dir) / "users" / user_id
        self.sync_dir = self.user_dir / "sync"

    @staticmethod
    def find_user(data_dir: Path, email: str) -> str:
        """The user directory for `email`, matched the way rmfakecloud names
        it. Refuses when no account exists: rmfakecloud's first login CREATES
        an admin, so nothing here may ever be the first login."""
        users = Path(data_dir) / "users"
        known = (
            {p.name for p in users.iterdir() if (p / ".userprofile").is_file()}
            if users.is_dir()
            else set()
        )
        for candidate in (email, sanitize_email(email)):
            if candidate in known:
                return candidate
        if not known:
            raise NoAccount(
                f"rmfakecloud has no account yet under {users} "
                "(notes-sync-init creates it; nothing here may create one)"
            )
        raise StoreError(f"no rmfakecloud account for {email!r} under {users}; it has {sorted(known)}")

    def root_path(self) -> Path:
        return self.sync_dir / "root"

    def root_hash(self) -> str | None:
        try:
            value = self.root_path().read_text().strip()
        except FileNotFoundError:
            return None
        if not value:
            return None
        if not HEX64.fullmatch(value):
            raise StoreError(f"root holds {value[:80]!r}, not a hash")
        return value

    def blob(self, h: str, *, verify: bool = True) -> bytes:
        if not HEX64.fullmatch(h):
            raise StoreError(f"not a blob hash: {h!r}")
        try:
            data = (self.sync_dir / h).read_bytes()
        except FileNotFoundError:
            raise StoreError(f"blob {h} is missing") from None
        # Index blobs are named by a hash of their children's hashes, not of
        # their own bytes, so only file blobs can be checked this way.
        if verify and hashlib.sha256(data).hexdigest() != h:
            raise StoreError(f"blob {h} does not match its hash")
        return data

    def docs(self) -> tuple[dict[str, Doc], list[str]]:
        """Every document in the current tree, plus one message per document
        that could not be read (skipped, not fatal)."""
        root = self.root_hash()
        if root is None:
            return {}, []
        docs: dict[str, Doc] = {}
        problems: list[str] = []
        for entry in parse_index(self.blob(root, verify=False)):
            try:
                files = {f.name: f for f in parse_index(self.blob(entry.hash, verify=False))}
                meta = files.get(f"{entry.name}.metadata")
                if meta is None:
                    raise StoreError("no .metadata file")
                metadata = json.loads(self.blob(meta.hash))
                content_entry = files.get(f"{entry.name}.content")
                content = json.loads(self.blob(content_entry.hash)) if content_entry else {}
            except (StoreError, ValueError) as exc:
                problems.append(f"document {entry.name}: {exc}")
                continue
            docs[entry.name] = Doc(entry.name, entry.hash, files, metadata, content)
        return docs, problems


def ancestry(docs: dict[str, Doc], doc: Doc) -> list[Doc] | None:
    """Folders from the top level down to `doc`'s parent, or None when the
    document is in the trash or hangs off a folder that is gone."""
    chain: list[Doc] = []
    seen: set[str] = set()
    parent = doc.parent
    while parent:
        if parent == TRASH or parent in seen:
            return None
        seen.add(parent)
        folder = docs.get(parent)
        if folder is None or not folder.is_folder or folder.deleted:
            return None
        chain.append(folder)
        parent = folder.parent
    chain.reverse()
    return chain
