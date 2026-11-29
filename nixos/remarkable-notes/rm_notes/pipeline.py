"""Tablet documents -> markdown, in three lanes.

    Import/<anything>   import       a note in <vault>/inbox, the original
                                     archived under <archive>, then the
                                     document moved to the tablet's Archive/
    everything else     typed        <vault>/remarkable/typed/<path>.md
                        handwritten  <vault>/remarkable/handwritten/<path>.md
                                     plus <path>.pages/page-NN.svg

Notebooks only: PDFs and EPUBs are reading material, not notes. The trash and
the tablet's Archive/ folder are never read. A notebook with typed text AND
handwriting lands in both mirror lanes, each linking the other.

The mirror lanes follow the tablet: a changed notebook rewrites its notes, a
renamed or moved one moves them. A note someone edited is never overwritten
or moved — the tablet's newer version goes beside it as <name>.rm-update.md.
Nothing is ever deleted: a notebook that leaves the tablet keeps its notes,
marked `status: removed-from-tablet`.

The import lane is one-way. The archive copy is written and verified before
the inbox note, and both before the tablet copy moves; each step is skipped
once done, so an interrupted run resumes where it stopped. The archive
manifest is the lane's ledger. The move is the only write anywhere near
rmfakecloud, and it goes through rmfakecloud's API (rmfc.py).
"""

from __future__ import annotations

import hashlib
import json
import os
import shutil
import time
import zipfile
from dataclasses import dataclass
from pathlib import Path

from . import notes
from .render import Page, render_page
from .rmfc import Rmfc, RmfcError
from .store import Doc, NoAccount, Store, StoreError, ancestry
from .transcribe import ENGINE, transcribe

# Part of every source key: bumping it re-renders every mirror note on the
# next run (edited ones excepted, as always).
CONVERTER = "rm-notes/1"

REMOVED = "removed-from-tablet"


@dataclass
class Config:
    data_dir: Path
    email: str
    vault: Path
    archive: Path
    state_dir: Path
    rmfc_url: str = "http://127.0.0.1:10200"
    password_file: Path | None = None
    ntfy_url: str | None = None
    import_folder: str = "Import"
    archive_folder: str = "Archive"

    @property
    def typed_dir(self) -> Path:
        return self.vault / "remarkable" / "typed"

    @property
    def handwritten_dir(self) -> Path:
        return self.vault / "remarkable" / "handwritten"

    @property
    def inbox_dir(self) -> Path:
        return self.vault / "inbox"


def _now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def _iso_ms(ms: int) -> str | None:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(ms / 1000)) if ms else None


def assets_dir(note_path: Path) -> Path:
    return note_path.with_name(note_path.stem + ".pages")


class Pipeline:
    def __init__(self, cfg: Config, log: notes.Log, api: Rmfc | None = None):
        self.cfg = cfg
        self.log = log
        self._api = api
        self.store: Store | None = None
        self.docs: dict[str, Doc] = {}

    # ------------------------------------------------------------------ run

    def run(self, force: bool = False) -> None:
        cfg, log = self.cfg, self.log
        try:
            user = Store.find_user(cfg.data_dir, cfg.email)
        except NoAccount as exc:
            log.info(f"{exc}; nothing to do")
            return
        self.store = Store(cfg.data_dir, user)
        root = self.store.root_hash()
        if root is None:
            log.info("no tablet has synced yet; nothing to do")
            return

        # The root hash IS the sync generation: unchanged root, unchanged
        # tablet. The stamp is a cache, not a ledger — losing it costs one
        # full pass that writes nothing.
        stamp = cfg.state_dir / "last-root"
        key = f"{root} {CONVERTER} {ENGINE}"
        if not force and stamp.is_file() and stamp.read_text() == key:
            log.info(f"root {root[:12]} unchanged; nothing to do")
            return

        self.docs, problems = self.store.docs()
        for problem in problems:
            log.error(problem)
        mirror, imports = self.classify()
        log.info(f"root {root[:12]}: {len(mirror)} notebooks to mirror, {len(imports)} to import")
        self.mirror_lane(mirror)
        self.import_lane(imports)

        if not log.errors:
            cfg.state_dir.mkdir(parents=True, exist_ok=True)
            stamp.write_text(key)

    def lanes(self) -> dict[str, tuple[str, list[Doc] | None]]:
        """Every document's lane: mirror, import, or why it has none (folder,
        trash, archived, skipped for not being a notebook)."""
        import_ids = {d.id for d in self.top_folders(self.cfg.import_folder)}
        archive_ids = {d.id for d in self.top_folders(self.cfg.archive_folder)}
        out = {}
        for doc in sorted(self.docs.values(), key=lambda d: d.id):
            chain = ancestry(self.docs, doc)
            top = chain[0].id if chain else None
            if doc.is_folder:
                lane = "folder"
            elif doc.deleted or chain is None:
                lane = "trash"
            elif top in archive_ids:
                lane = "archived"
            elif doc.file_type not in ("notebook", ""):
                lane = "skipped"
            elif top in import_ids:
                lane = "import"
            else:
                lane = "mirror"
            out[doc.id] = (lane, chain)
        return out

    def classify(self) -> tuple[list[tuple[Doc, list[Doc]]], list[tuple[Doc, list[Doc]]]]:
        lanes = self.lanes()
        pick = lambda want: [(self.docs[i], chain) for i, (lane, chain) in lanes.items() if lane == want]
        return pick("mirror"), pick("import")

    def top_folders(self, name: str) -> list[Doc]:
        return sorted(
            (d for d in self.docs.values() if d.is_folder and not d.deleted and d.parent == "" and d.name == name),
            key=lambda d: d.id,
        )

    def render(self, doc: Doc) -> list[Page]:
        pages = []
        for number, page_id in enumerate(doc.page_ids(), 1):
            entry = doc.page_entry(page_id)
            data = self.store.blob(entry.hash) if entry else None
            pages.append(render_page(number, page_id, entry.hash if entry else None, data))
        return pages

    # -------------------------------------------------------- mirror lanes

    def mirror_lane(self, items: list[tuple[Doc, list[Doc]]]) -> None:
        old_typed = notes.scan(self.cfg.typed_dir)
        old_hand = notes.scan(self.cfg.handwritten_dir)
        paths = self.assign_paths(items)
        live = set()
        for doc, chain in items:
            live.add(doc.id)
            try:
                self.mirror_doc(doc, chain, paths[doc.id], old_typed.get(doc.id, []), old_hand.get(doc.id, []))
            except (StoreError, OSError) as exc:
                self.log.error(f"{doc.name!r} ({doc.id}): {exc}")
        for found in (old_typed, old_hand):
            for doc_id, stale in found.items():
                if doc_id not in live:
                    for note in stale:
                        self.mark_removed(note)

    @staticmethod
    def assign_paths(items: list[tuple[Doc, list[Doc]]]) -> dict[str, list[str]]:
        """Tablet path -> vault path. Two notebooks that would land on the same
        file (same name in one folder, or names differing only in case, which
        macOS and Windows peers cannot hold apart) both get their id's first
        eight characters appended, so neither one's path depends on the other."""
        base = {
            doc.id: [notes.safe_name(f.name, f.id[:8]) for f in chain] + [notes.safe_name(doc.name, doc.id[:8])]
            for doc, chain in items
        }
        groups: dict[str, list[str]] = {}
        for doc_id, parts in base.items():
            groups.setdefault("/".join(parts).casefold(), []).append(doc_id)
        out = {}
        for ids in groups.values():
            for doc_id in ids:
                parts = list(base[doc_id])
                if len(ids) > 1:
                    parts[-1] = f"{parts[-1]} ({doc_id[:8]})"
                out[doc_id] = parts
        return out

    @staticmethod
    def place(root: Path, parts: list[str], doc_id: str) -> Path:
        path = root.joinpath(*parts[:-1], parts[-1] + ".md")
        if path.exists():
            note = notes.read(path)
            if note is None or note.fm.get("rm_doc_id") != doc_id:
                # Someone else's file already sits there; never take it over.
                path = root.joinpath(*parts[:-1], f"{parts[-1]} ({doc_id[:8]}).md")
        return path

    def source_key(self, doc: Doc, folder: str) -> str:
        h = hashlib.sha256()
        for part in (doc.content_key(), doc.name, folder, CONVERTER, ENGINE):
            h.update(part.encode("utf-8") + b"\n")
        return h.hexdigest()

    def mirror_doc(self, doc: Doc, chain: list[Doc], parts: list[str], old_t: list, old_h: list) -> None:
        folder = "/".join(f.name for f in chain)
        source = self.source_key(doc, folder)
        want_t = self.place(self.cfg.typed_dir, parts, doc.id)
        want_h = self.place(self.cfg.handwritten_dir, parts, doc.id)

        current = [(n, want_t) for n in old_t] + [(n, want_h) for n in old_h]
        if current and all(
            n.fm.get("rm_source_sha256") == source and n.fm.get("status") != REMOVED and n.path == want
            for n, want in current
        ):
            return

        pages = self.render(doc)
        typed = "\n\n".join(p.typed for p in pages if p.typed)
        has_hand = any(p.strokes or p.error for p in pages)
        t_path = self.settle(old_t, want_t)
        h_path = self.settle(old_h, want_h)

        common = {
            "title": doc.name,
            "rm_doc_id": doc.id,
            "rm_path": folder,
            "rm_modified": _iso_ms(doc.last_modified_ms),
            "rm_source_sha256": source,
            "rm_converter": CONVERTER,
        }

        if typed or old_t:
            body = f"# {doc.name}\n\n" + (typed or "_The tablet copy has no typed text._") + "\n"
            if has_hand:
                body += f"\nHandwritten pages: [{doc.name}]({notes.link(h_path, t_path.parent)})\n"
            self.put(t_path, {**common, "rm_lane": "typed", "status": "mirror"}, body)

        if has_hand or old_h:
            body, status = self.page_body(doc, pages, h_path, typed_link=t_path if typed else None)
            self.put(h_path, {**common, "rm_lane": "handwritten", "status": status}, body)

    def settle(self, old: list, want: Path) -> Path:
        """Where this document's note lives now: moved to follow a tablet
        rename or move, unless someone edited it."""
        if not old:
            return want
        note = next((n for n in old if n.path == want), old[0])
        if note.path == want or note.edited or want.exists():
            return note.path
        want.parent.mkdir(parents=True, exist_ok=True)
        os.replace(note.path, want)
        self.log.change(f"moved {note.path} -> {want}")
        old_assets, new_assets = assets_dir(note.path), assets_dir(want)
        if old_assets.is_dir() and not new_assets.exists():
            os.replace(old_assets, new_assets)
            self.log.change(f"moved {old_assets} -> {new_assets}")
        note.path = want
        return want

    def page_body(self, doc: Doc, pages: list[Page], note_path: Path, typed_link: Path | None):
        """Every page that has anything on it, as its image first and its
        transcript second: a transcript is a search index, never a stand-in for
        the page."""
        assets = assets_dir(note_path)
        lines = [f"# {doc.name}", ""]
        if typed_link is not None:
            lines += [f"Typed text: [{doc.name}]({notes.link(typed_link, note_path.parent)})", ""]
        unreadable = transcribed = handwritten = 0
        for page in pages:
            if page.blank:
                continue
            lines += [f"## Page {page.number}", ""]
            if page.error:
                unreadable += 1
                lines += [f"> Page {page.number} could not be read: {page.error}", ""]
                continue
            if page.svg is not None:
                svg = assets / f"page-{page.number:02}.svg"
                notes.write(svg, page.svg, self.log)
                lines += [f"![Page {page.number}]({notes.link(svg, note_path.parent)})", ""]
            if page.strokes:
                handwritten += 1
                text = transcribe(page)
                if text:
                    transcribed += 1
                    lines += ["### Transcript", "", text, ""]
                else:
                    lines += ["<!-- transcript: none -->", ""]
        if unreadable:
            status = "unreadable-pages"
        elif handwritten and transcribed == handwritten:
            status = "needs-review"
        else:
            status = "no-transcript"
        return "\n".join(lines), status

    def put(self, path: Path, fm: dict, body: str) -> None:
        existing = notes.read(path)
        if existing is not None and existing.edited:
            conflict = path.with_name(path.stem + notes.CONFLICT_SUFFIX)
            if notes.write(conflict, notes.render({**fm, "status": "conflict"}, body), self.log, "wrote conflict copy"):
                self.log.conflict(f"{path} was edited by hand; the tablet's newer version is {conflict.name}")
            return
        notes.write(path, notes.render(fm, body), self.log)

    def mark_removed(self, note: notes.Note) -> None:
        if note.fm.get("status") == REMOVED or note.edited:
            return
        notes.write(note.path, notes.render({**note.fm, "status": REMOVED}, note.body), self.log, "marked removed")

    # ---------------------------------------------------------- import lane

    def import_lane(self, items: list[tuple[Doc, list[Doc]]]) -> None:
        for doc, chain in items:
            try:
                self.import_doc(doc, chain)
            except (StoreError, RmfcError, OSError, zipfile.BadZipFile, ValueError) as exc:
                self.log.error(f"import of {doc.name!r} ({doc.id}): {exc}")

    def import_doc(self, doc: Doc, chain: list[Doc]) -> None:
        key = doc.content_key()
        adir = self.cfg.archive / doc.id / key[:16]
        manifest = self.read_manifest(adir)
        if manifest is None:
            manifest = self.archive(doc, chain, key, adir)
        self.verify_archive(adir, manifest)
        if not manifest.get("note"):
            note = self.write_inbox_note(doc, key, adir)
            manifest["note"] = str(note.relative_to(self.cfg.vault))
            self.save_manifest(adir, manifest)
        # The document is in Import/ right now, so it goes to Archive/ — again,
        # if someone moved it back without changing it.
        folder_id = self.archive_folder_id()
        self.api().move(doc.id, doc.name, folder_id)
        self.log.change(f"moved {doc.name!r} ({doc.id}) into the tablet's {self.cfg.archive_folder}/")
        manifest.setdefault("moves", []).append(_now())
        self.save_manifest(adir, manifest)

    @staticmethod
    def read_manifest(adir: Path) -> dict | None:
        path = adir / "manifest.json"
        if not path.is_file():
            if adir.exists():
                raise StoreError(f"{adir} exists without a manifest; refusing to touch it")
            return None
        return json.loads(path.read_text())

    @staticmethod
    def save_manifest(adir: Path, manifest: dict) -> None:
        tmp = adir / f".manifest.json{notes.TMP_SUFFIX}"
        tmp.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        os.replace(tmp, adir / "manifest.json")

    def archive(self, doc: Doc, chain: list[Doc], key: str, adir: Path) -> dict:
        """The tablet's own export format (a .rmdoc is a zip of the document's
        files under their sync names), so an archived original can be uploaded
        back through rmfakecloud's web UI unchanged."""
        blobs = {name: (entry.hash, self.store.blob(entry.hash)) for name, entry in sorted(doc.files.items())}
        tmp = adir.with_name(f".{adir.name}.tmp")
        if tmp.exists():
            shutil.rmtree(tmp)  # an interrupted run's own scratch, never an archive
        (tmp / "pages").mkdir(parents=True)
        with zipfile.ZipFile(tmp / "document.rmdoc", "w", zipfile.ZIP_DEFLATED) as zf:
            for name, (_, data) in blobs.items():
                zf.writestr(name, data)
        for page in self.render(doc):
            if page.svg is not None:
                (tmp / "pages" / f"page-{page.number:02}.svg").write_text(page.svg)
        manifest = {
            "doc_id": doc.id,
            "name": doc.name,
            "tablet_path": "/".join(f.name for f in chain),
            "content_sha256": key,
            "archived_at": _now(),
            "files": {name: h for name, (h, _) in blobs.items()},
            "note": None,
        }
        (tmp / "manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
        os.rename(tmp, adir)
        self.log.change(f"archived {doc.name!r} ({doc.id}) to {adir}")
        return manifest

    @staticmethod
    def verify_archive(adir: Path, manifest: dict) -> None:
        with zipfile.ZipFile(adir / "document.rmdoc") as zf:
            for name, h in manifest["files"].items():
                if hashlib.sha256(zf.read(name)).hexdigest() != h:
                    raise StoreError(f"archive {adir}: {name} does not match its hash")

    def write_inbox_note(self, doc: Doc, key: str, adir: Path) -> Path:
        inbox = self.cfg.inbox_dir
        stem = notes.safe_name(doc.name, doc.id[:8])
        path, n = inbox / f"{stem}.md", 1
        while path.exists() or assets_dir(path).exists():
            n += 1
            path = inbox / f"{stem} ({n}).md"
        pages = self.render(doc)
        typed = "\n\n".join(p.typed for p in pages if p.typed)
        body, hand_status = self.page_body(doc, pages, path, typed_link=None)
        if typed:
            title, _, rest = body.partition("\n\n")
            body = f"{title}\n\n{typed}\n\n{rest}"
        if hand_status != "no-transcript":
            status = hand_status
        elif any(p.strokes for p in pages):
            status = "needs-transcript"
        else:
            status = "imported"
        fm = {
            "title": doc.name,
            "rm_doc_id": doc.id,
            "rm_lane": "import",
            "rm_content_sha256": key,
            "rm_archive": str(adir),
            "rm_imported": _now(),
            "status": status,
        }
        notes.write(path, notes.render(fm, body), self.log, "imported")
        return path

    def archive_folder_id(self) -> str:
        found = self.top_folders(self.cfg.archive_folder)
        if found:
            return found[0].id
        folder_id = self.api().create_folder(self.cfg.archive_folder, "")
        self.log.change(f"created the tablet folder {self.cfg.archive_folder}/ ({folder_id})")
        # Stand-in until the next run reads it back from the tree.
        self.docs[folder_id] = Doc(
            folder_id, "", {}, {"visibleName": self.cfg.archive_folder, "type": "CollectionType", "parent": ""}, {}
        )
        return folder_id

    def api(self) -> Rmfc:
        if self._api is None:
            if self.cfg.password_file is None:
                raise RmfcError("no rmfakecloud password configured; the import lane cannot move documents")
            password = Path(self.cfg.password_file).read_text().strip()
            self._api = Rmfc(self.cfg.rmfc_url, self.cfg.email, password)
        return self._api
