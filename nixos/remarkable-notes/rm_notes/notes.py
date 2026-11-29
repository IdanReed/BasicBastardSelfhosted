"""Markdown notes with front matter, written compare-then-rename.

Front matter is the pipeline's whole memory for the mirror lanes: which tablet
document a note came from (`rm_doc_id`), what its pages said when it was
written (`rm_source_sha256`), and what the body looked like (`rm_body_sha256`).
The last one is the human-edit guard: a body that no longer hashes to it was
edited by someone, and is never overwritten.

Values are JSON scalars, which YAML reads as double-quoted strings, numbers or
null, so any front-matter-aware tool sees ordinary YAML.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import sys
import unicodedata
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import quote

FENCE = "---\n"
TMP_SUFFIX = ".rm-notes-tmp"
CONFLICT_SUFFIX = ".rm-update.md"

_UNSAFE = re.compile(r'[\x00-\x1f\x7f/\\<>:"|?*]')


class Log:
    """Every mutation logs `rm-notes: CHANGE: ...`; a second run over the
    same tablet state must log none."""

    def __init__(self, stream=None):
        self.stream = stream or sys.stdout
        self.changes: list[str] = []
        self.conflicts: list[str] = []
        self.errors: list[str] = []

    def _emit(self, kind: str, msg: str):
        print(f"rm-notes: {kind}{msg}", file=self.stream, flush=True)

    def info(self, msg: str):
        self._emit("", msg)

    def change(self, msg: str):
        self.changes.append(msg)
        self._emit("CHANGE: ", msg)

    def conflict(self, msg: str):
        self.conflicts.append(msg)
        self._emit("CONFLICT: ", msg)

    def error(self, msg: str):
        self.errors.append(msg)
        self._emit("ERROR: ", msg)


def body_sha(body: str) -> str:
    return hashlib.sha256(body.encode("utf-8")).hexdigest()


def safe_name(name: str, fallback: str) -> str:
    """A tablet name as one path component that every Syncthing peer
    (Linux, macOS, Windows, Android) can hold."""
    name = unicodedata.normalize("NFC", name)
    name = _UNSAFE.sub("_", name).strip().strip(".").strip()
    return name[:120] or fallback


def link(target: Path, start: Path) -> str:
    """A relative markdown link destination, percent-encoded so spaces work
    in every renderer."""
    return quote(os.path.relpath(target, start).replace(os.sep, "/"), safe="/")


@dataclass
class Note:
    path: Path
    fm: dict
    body: str

    @property
    def edited(self) -> bool:
        return self.fm.get("rm_body_sha256") != body_sha(self.body)


def render(fm: dict, body: str) -> str:
    fm = {k: v for k, v in fm.items() if k != "rm_body_sha256"}
    fm["rm_body_sha256"] = body_sha(body)
    lines = [f"{k}: {json.dumps(v, ensure_ascii=False)}" for k, v in fm.items()]
    return FENCE + "\n".join(lines) + "\n" + FENCE + body


def parse(text: str) -> tuple[dict, str] | None:
    if not text.startswith(FENCE):
        return None
    end = text.find("\n" + FENCE, len(FENCE) - 1)
    if end < 0:
        return None
    fm: dict = {}
    for line in text[len(FENCE) : end].split("\n"):
        key, sep, raw = line.partition(":")
        if not sep:
            continue
        raw = raw.strip()
        try:
            fm[key.strip()] = json.loads(raw)
        except ValueError:
            fm[key.strip()] = raw
    return fm, text[end + 1 + len(FENCE) :]


def read(path: Path) -> Note | None:
    try:
        parsed = parse(path.read_text(encoding="utf-8"))
    except (FileNotFoundError, UnicodeDecodeError):
        return None
    if parsed is None:
        return None
    return Note(path, *parsed)


def scan(root: Path) -> dict[str, list[Note]]:
    """Every note under `root` that this pipeline wrote, by tablet document."""
    found: dict[str, list[Note]] = {}
    if not root.is_dir():
        return found
    for path in sorted(root.rglob("*.md")):
        # Our own conflict copies, and Syncthing's (same front matter, so
        # they would otherwise pass for the note itself).
        if path.name.endswith(CONFLICT_SUFFIX) or ".sync-conflict-" in path.name:
            continue
        note = read(path)
        if note and isinstance(note.fm.get("rm_doc_id"), str):
            found.setdefault(note.fm["rm_doc_id"], []).append(note)
    return found


def write(path: Path, data: str | bytes, log: Log, what: str = "wrote") -> bool:
    """Write only if the bytes differ, through a temp file and a rename, so a
    reader (Syncthing, a git sidecar) never sees half a file and an unchanged
    file keeps its mtime."""
    raw = data.encode("utf-8") if isinstance(data, str) else data
    try:
        if path.read_bytes() == raw:
            return False
    except FileNotFoundError:
        pass
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}{TMP_SUFFIX}")
    with open(tmp, "wb") as fh:
        fh.write(raw)
        fh.flush()
        os.fsync(fh.fileno())
    os.replace(tmp, path)
    log.change(f"{what} {path}")
    return True
