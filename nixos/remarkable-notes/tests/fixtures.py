"""Synthetic notebooks, in the tablet's formats, for tests that have no tablet.

Pages are real v6 .rm files written by rmscene. FakeCloud lays them out the
way rmfakecloud 0.0.31 does on disk (store.py has the format); the VM suite
instead uploads `rmdoc()` zips through rmfakecloud's own API, which proves the
layout against the real thing.

Run as a script, it writes the VM suite's .rmdoc files:
    python fixtures.py <out-dir>
"""

from __future__ import annotations

import hashlib
import io
import json
import sys
import uuid
import zipfile
from pathlib import Path

from rmscene import CrdtId, LwwValue, write_blocks
from rmscene import scene_items as si
from rmscene.crdt_sequence import CrdtSequence, CrdtSequenceItem
from rmscene.scene_stream import (
    AuthorIdsBlock,
    MigrationInfoBlock,
    PageInfoBlock,
    RootTextBlock,
    SceneGroupItemBlock,
    SceneLineItemBlock,
    SceneTreeBlock,
    TreeNodeBlock,
)

S = si.ParagraphStyle
LAYER = CrdtId(0, 11)


def page(paragraphs: list[tuple[si.ParagraphStyle, str]] | None = None, strokes: int = 0) -> bytes:
    """One v6 page: typed paragraphs (style, text) and/or `strokes` lines."""
    blocks = [
        AuthorIdsBlock(author_uuids={1: uuid.UUID(int=1)}),
        MigrationInfoBlock(migration_id=CrdtId(1, 1), is_device=True),
        PageInfoBlock(loads_count=1, merges_count=0, text_chars_count=0, text_lines_count=0),
        SceneTreeBlock(tree_id=LAYER, node_id=CrdtId(0, 0), is_update=True, parent_id=CrdtId(0, 1)),
    ]
    if paragraphs:
        text = "\n".join(t for _, t in paragraphs)
        styles, offset = {}, 0
        for i, (style, chunk) in enumerate(paragraphs):
            # A paragraph's style is keyed by the id of the newline before it
            # (the first one by the end marker); char k has id (1, 16 + k).
            start = CrdtId(0, 0) if i == 0 else CrdtId(1, 16 + offset - 1)
            styles[start] = LwwValue(timestamp=CrdtId(1, 15), value=style)
            offset += len(chunk) + 1
        blocks.append(
            RootTextBlock(
                block_id=CrdtId(0, 0),
                value=si.Text(
                    items=CrdtSequence(
                        [CrdtSequenceItem(CrdtId(1, 16), CrdtId(0, 0), CrdtId(0, 0), 0, text)]
                    ),
                    styles=styles,
                    pos_x=-468.0,
                    pos_y=234.0,
                    width=936.0,
                ),
            )
        )
    blocks += [
        TreeNodeBlock(si.Group(node_id=CrdtId(0, 1))),
        TreeNodeBlock(si.Group(node_id=LAYER, label=LwwValue(CrdtId(0, 12), "Layer 1"))),
        SceneGroupItemBlock(
            parent_id=CrdtId(0, 1),
            item=CrdtSequenceItem(CrdtId(0, 13), CrdtId(0, 0), CrdtId(0, 0), 0, LAYER),
        ),
    ]
    left = CrdtId(0, 0)
    for n in range(strokes):
        item_id = CrdtId(1, 1000 + n)
        points = [si.Point(x=-300.0 + 40 * k, y=300.0 + 60 * n + 5 * k, speed=1, direction=1, width=3, pressure=100) for k in range(12)]
        line = si.Line(
            color=si.PenColor.BLACK,
            tool=si.Pen.BALLPOINT_2,
            points=points,
            thickness_scale=1.0,
            starting_length=0.0,
        )
        blocks.append(SceneLineItemBlock(parent_id=LAYER, item=CrdtSequenceItem(item_id, left, CrdtId(0, 0), 0, line)))
        left = item_id
    buf = io.BytesIO()
    write_blocks(buf, blocks, options={"version": "3.3.2"})
    return buf.getvalue()


def _uuid(label: str) -> str:
    h = hashlib.sha256(label.encode()).hexdigest()
    return f"{h[:8]}-{h[8:12]}-{h[12:16]}-{h[16:20]}-{h[20:32]}"


def notebook(doc_id: str, name: str, pages: list[bytes | None], parent: str = "", file_type: str = "notebook") -> dict[str, bytes]:
    page_ids = [_uuid(f"{doc_id}/page/{i}") for i in range(len(pages))]
    content = {
        "fileType": file_type,
        "formatVersion": 2,
        "pageCount": len(pages),
        "cPages": {
            "pages": [{"id": pid, "idx": {"timestamp": "1:2", "value": f"b{i:04d}"}} for i, pid in enumerate(page_ids)]
        },
    }
    files = {
        f"{doc_id}.metadata": json.dumps(metadata(name, parent)).encode(),
        f"{doc_id}.content": json.dumps(content).encode(),
    }
    for pid, data in zip(page_ids, pages):
        if data is not None:
            files[f"{doc_id}/{pid}.rm"] = data
    return files


def folder(doc_id: str, name: str, parent: str = "") -> dict[str, bytes]:
    return {f"{doc_id}.metadata": json.dumps(metadata(name, parent, "CollectionType")).encode()}


def metadata(name: str, parent: str = "", kind: str = "DocumentType") -> dict:
    return {
        "visibleName": name,
        "type": kind,
        "parent": parent,
        "createdTime": "1700000000000",
        "lastModified": "1700000000000",
        "lastOpened": "0",
        "lastOpenedPage": 0,
        "version": 1,
        "pinned": False,
        "synced": True,
        "modified": False,
        "deleted": False,
        "metadatamodified": False,
    }


def rmdoc(files: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for name, data in files.items():
            zf.writestr(name, data)
    return buf.getvalue()


def _index_hash(entries: list[tuple[str, str]]) -> str:
    h = hashlib.sha256()
    for _, blob in sorted(entries):
        h.update(bytes.fromhex(blob))
    return h.hexdigest()


class FakeCloud:
    """rmfakecloud's on-disk tree, written directly (tests only)."""

    def __init__(self, data_dir: Path, email: str = "idan@test.invalid", schema: str = "4"):
        self.user = Path(data_dir) / "users" / email
        self.sync = self.user / "sync"
        self.sync.mkdir(parents=True, exist_ok=True)
        (self.user / ".userprofile").write_text(f"id: {email}\nemail: {email}\n")
        self.schema = schema
        self.docs: dict[str, dict[str, bytes]] = {}

    def put(self, doc_id: str, files: dict[str, bytes]) -> "FakeCloud":
        self.docs[doc_id] = dict(files)
        return self

    def remove(self, doc_id: str) -> "FakeCloud":
        self.docs.pop(doc_id, None)
        return self

    def set_meta(self, doc_id: str, **changes) -> "FakeCloud":
        name = f"{doc_id}.metadata"
        meta = json.loads(self.docs[doc_id][name])
        meta.update(changes)
        self.docs[doc_id][name] = json.dumps(meta).encode()
        return self

    def _blob(self, data: bytes) -> str:
        h = hashlib.sha256(data).hexdigest()
        (self.sync / h).write_bytes(data)
        return h

    def _index(self, lines: list[str], total: int) -> bytes:
        head = ["3"] if self.schema == "3" else ["4", f"0:.:{len(lines)}:{total}"]
        return ("\n".join(head + lines) + "\n").encode()

    def commit(self) -> str:
        root_lines, root_entries, root_size = [], [], 0
        for doc_id in sorted(self.docs):
            files = self.docs[doc_id]
            lines, entries, size = [], [], 0
            for name in sorted(files):
                h = self._blob(files[name])
                lines.append(f"{h}:0:{name}:0:{len(files[name])}")
                entries.append((name, h))
                size += len(files[name])
            doc_hash = _index_hash(entries)
            (self.sync / doc_hash).write_bytes(self._index(lines, size))
            root_lines.append(f"{doc_hash}:80000000:{doc_id}:{len(files)}:{size}")
            root_entries.append((doc_id, doc_hash))
            root_size += size
        root = _index_hash(root_entries)
        (self.sync / root).write_bytes(self._index(root_lines, root_size))
        (self.sync / "root").write_text(root)
        return root


# The VM suite's documents: one per lane, plus a folder to put one in.
def suite_documents() -> dict[str, dict[str, bytes]]:
    typed = page([(S.HEADING, "Groceries"), (S.CHECKBOX, "milk"), (S.CHECKBOX_CHECKED, "eggs"), (S.PLAIN, "Remember the receipt.")])
    return {
        "typed-list": notebook("11111111-1111-4111-8111-111111111111", "Groceries", [typed]),
        "sketch": notebook("22222222-2222-4222-8222-222222222222", "Sketch", [page(strokes=3), None, page(strokes=1)]),
        "to-import": notebook("33333333-3333-4333-8333-333333333333", "Meeting notes", [page([(S.PLAIN, "typed header")], strokes=2)]),
    }


if __name__ == "__main__":
    out = Path(sys.argv[1])
    out.mkdir(parents=True, exist_ok=True)
    for label, files in suite_documents().items():
        (out / f"{label}.rmdoc").write_bytes(rmdoc(files))
