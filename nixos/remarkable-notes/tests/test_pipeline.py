"""Unit tests: run at package build time, offline, no tablet and no VM.

The store layout here is FakeCloud's reading of rmfakecloud's code; the VM
suite (tests/suites/remarkable-notes.nix) checks the same pipeline against
rmfakecloud itself.
"""

from __future__ import annotations

import json
import zipfile
from pathlib import Path

import pytest

from fixtures import S, FakeCloud, folder, notebook, page
from rm_notes import cli, notes
from rm_notes.pipeline import Config, Pipeline
from rm_notes.render import render_page, typed_markdown
from rm_notes.store import Store, StoreError, parse_index

EMAIL = "idan@test.invalid"
WORK = "aaaaaaaa-0000-4000-8000-000000000001"
IMPORT = "aaaaaaaa-0000-4000-8000-000000000002"
TYPED = "bbbbbbbb-0000-4000-8000-000000000001"
HAND = "bbbbbbbb-0000-4000-8000-000000000002"
MIXED = "bbbbbbbb-0000-4000-8000-000000000003"
TRASHED = "bbbbbbbb-0000-4000-8000-000000000004"
PDF = "bbbbbbbb-0000-4000-8000-000000000005"
INBOX_DOC = "cccccccc-0000-4000-8000-000000000001"


class FakeApi:
    """rmfakecloud's move and create-folder, applied straight to the fake tree."""

    def __init__(self, cloud: FakeCloud):
        self.cloud = cloud
        self.moves: list[tuple[str, str, str]] = []
        self.folders: list[str] = []

    def create_folder(self, name: str, parent: str = "") -> str:
        folder_id = "dddddddd-0000-4000-8000-00000000000a"
        self.cloud.put(folder_id, folder(folder_id, name, parent)).commit()
        self.folders.append(name)
        return folder_id

    def move(self, doc_id: str, name: str, parent_id: str) -> None:
        self.moves.append((doc_id, name, parent_id))
        self.cloud.set_meta(doc_id, visibleName=name, parent=parent_id).commit()


@pytest.fixture
def env(tmp_path: Path):
    cloud = FakeCloud(tmp_path / "data", EMAIL)
    cfg = Config(
        data_dir=tmp_path / "data",
        email=EMAIL,
        vault=tmp_path / "vault",
        archive=tmp_path / "archive",
        state_dir=tmp_path / "state",
    )
    return cloud, cfg


def run(cfg, api=None, force=True) -> notes.Log:
    log = notes.Log()
    Pipeline(cfg, log, api=api).run(force=force)
    return log


def typed_page():
    return page([(S.HEADING, "Plan"), (S.PLAIN, "First line."), (S.CHECKBOX, "call bank"), (S.CHECKBOX_CHECKED, "pay rent"), (S.BULLET, "a"), (S.BULLET, "b")])


def standard(cloud: FakeCloud) -> FakeCloud:
    cloud.put(WORK, folder(WORK, "Work"))
    cloud.put(TYPED, notebook(TYPED, "Plan", [typed_page()], parent=WORK))
    cloud.put(HAND, notebook(HAND, "Sketch", [page(strokes=4), None, page(strokes=1)]))
    cloud.put(MIXED, notebook(MIXED, "Mixed", [page([(S.PLAIN, "typed bit")], strokes=2)]))
    cloud.put(TRASHED, notebook(TRASHED, "Gone", [page(strokes=1)], parent="trash"))
    cloud.put(PDF, notebook(PDF, "Paper", [page(strokes=1)], file_type="pdf"))
    cloud.commit()
    return cloud


# --------------------------------------------------------------- format bits


def test_index_schema_3_and_4():
    v3 = b"3\n" + b"a" * 64 + b":0:doc.metadata:0:12\n"
    assert parse_index(v3)[0].name == "doc.metadata"
    v4 = b"4\n0:.:1:12\n" + b"a" * 64 + b":0:doc.metadata:0:12\n"
    assert parse_index(v4)[0].size == 12
    with pytest.raises(StoreError, match="summary says 2"):
        parse_index(b"4\n0:.:2:12\n" + b"a" * 64 + b":0:doc.metadata:0:12\n")
    with pytest.raises(StoreError, match="unknown index schema"):
        parse_index(b"5\n")


def test_typed_markdown_styles():
    data = typed_page()
    p = render_page(1, "p", "h", data)
    assert p.error is None and p.strokes == 0
    assert p.typed == "# Plan\n\nFirst line.\n\n- [ ] call bank\n- [x] pay rent\n- a\n- b"


def test_strokes_render_and_old_format_is_refused():
    p = render_page(1, "p", "h", page(strokes=3))
    assert p.strokes == 3 and p.typed == "" and p.svg.lstrip().startswith("<?xml")
    old = render_page(1, "p", "h", b"reMarkable .lines file, version=5          " + b"\0" * 20)
    assert old.error and "version=5" in old.error and old.svg is None


def test_page_order_follows_cpages_and_skips_deleted(env):
    cloud, _ = env
    files = notebook(HAND, "Order", [page(strokes=1), page(strokes=2), page(strokes=3)])
    content = json.loads(files[f"{HAND}.content"])
    pages = content["cPages"]["pages"]
    pages[0]["idx"]["value"], pages[2]["idx"]["value"] = "b9999", "a0000"
    pages[1]["deleted"] = {"timestamp": "1:3", "value": 1}
    files[f"{HAND}.content"] = json.dumps(content).encode()
    cloud.put(HAND, files).commit()
    doc = Store(cloud.user.parent.parent, EMAIL).docs()[0][HAND]
    assert doc.page_ids() == [pages[2]["id"], pages[0]["id"]]


def test_corrupt_blob_is_reported_not_trusted(env):
    cloud, cfg = env
    standard(cloud)
    doc = Store(cfg.data_dir, EMAIL).docs()[0][HAND]
    victim = next(e for n, e in doc.files.items() if n.endswith(".rm"))
    (cloud.sync / victim.hash).write_bytes(b"tampered")
    log = run(cfg)
    assert any("does not match its hash" in e for e in log.errors)


def test_never_the_first_login(tmp_path):
    with pytest.raises(StoreError, match="nothing here may create one"):
        Store.find_user(tmp_path / "empty", EMAIL)
    # Not provisioned yet is a calm no-op, not an error.
    cfg = Config(data_dir=tmp_path / "empty", email=EMAIL, vault=tmp_path / "v", archive=tmp_path / "a", state_dir=tmp_path / "s")
    log = run(cfg)
    assert log.errors == [] and log.changes == []


def test_someone_elses_account_is_an_error(tmp_path):
    FakeCloud(tmp_path / "data", "other@test.invalid")
    with pytest.raises(StoreError, match="other@test.invalid"):
        Store.find_user(tmp_path / "data", EMAIL)


def test_plus_addressed_email_resolves_like_rmfakecloud(tmp_path):
    FakeCloud(tmp_path, "idanrm@test.invalid")
    assert Store.find_user(tmp_path, "idan+rm@test.invalid") == "idanrm@test.invalid"


# --------------------------------------------------------------- mirror lanes


def test_mirror_lanes(env):
    cloud, cfg = env
    standard(cloud)
    log = run(cfg)
    assert not log.errors, log.errors

    typed = notes.read(cfg.typed_dir / "Work" / "Plan.md")
    assert typed.fm["rm_doc_id"] == TYPED and typed.fm["rm_lane"] == "typed"
    assert "- [ ] call bank\n- [x] pay rent" in typed.body
    assert not (cfg.handwritten_dir / "Work" / "Plan.md").exists()

    hand = notes.read(cfg.handwritten_dir / "Sketch.md")
    assert hand.fm["status"] == "no-transcript"
    assert "## Page 1" in hand.body and "## Page 3" in hand.body and "## Page 2" not in hand.body
    assert (cfg.handwritten_dir / "Sketch.pages" / "page-01.svg").is_file()
    assert "](Sketch.pages/page-01.svg)" in hand.body

    # Typed text and handwriting in one notebook: both lanes, linked both ways.
    assert "](../handwritten/Mixed.md)" in notes.read(cfg.typed_dir / "Mixed.md").body
    assert "](../typed/Mixed.md)" in notes.read(cfg.handwritten_dir / "Mixed.md").body

    everything = [p.name for p in cfg.vault.rglob("*")]
    assert not any("Gone" in n or "Paper" in n for n in everything), everything


def test_second_run_changes_nothing(env):
    cloud, cfg = env
    standard(cloud)
    run(cfg)
    assert run(cfg, force=True).changes == []
    shortcut = run(cfg, force=False)
    assert shortcut.changes == []


def test_edited_note_is_never_overwritten(env):
    cloud, cfg = env
    standard(cloud)
    run(cfg)
    path = cfg.typed_dir / "Work" / "Plan.md"
    edited = path.read_text() + "\nmy own line\n"
    path.write_text(edited)

    cloud.put(TYPED, notebook(TYPED, "Plan", [page([(S.PLAIN, "rewritten on the tablet")])], parent=WORK)).commit()
    log = run(cfg)
    assert path.read_text() == edited
    conflict = cfg.typed_dir / "Work" / "Plan.rm-update.md"
    assert "rewritten on the tablet" in conflict.read_text()
    assert len(log.conflicts) == 1
    assert run(cfg).conflicts == [] and run(cfg).changes == []


def test_rename_and_move_carry_the_notes(env):
    cloud, cfg = env
    standard(cloud)
    run(cfg)
    cloud.set_meta(HAND, visibleName="Sketch v2", parent=WORK).commit()
    log = run(cfg)
    assert not (cfg.handwritten_dir / "Sketch.md").exists()
    moved = notes.read(cfg.handwritten_dir / "Work" / "Sketch v2.md")
    assert moved.fm["rm_path"] == "Work"
    assert (cfg.handwritten_dir / "Work" / "Sketch v2.pages" / "page-01.svg").is_file()
    assert "](Sketch%20v2.pages/page-01.svg)" in moved.body
    assert any(c.startswith("moved ") for c in log.changes)


def test_removed_notebooks_keep_their_notes(env):
    cloud, cfg = env
    standard(cloud)
    run(cfg)
    cloud.set_meta(HAND, parent="trash").commit()
    run(cfg)
    note = notes.read(cfg.handwritten_dir / "Sketch.md")
    assert note.fm["status"] == "removed-from-tablet"
    assert run(cfg).changes == []
    # Restored from the trash: back to a live mirror.
    cloud.set_meta(HAND, parent="").commit()
    run(cfg)
    assert notes.read(cfg.handwritten_dir / "Sketch.md").fm["status"] == "no-transcript"


def test_same_name_same_folder_both_get_ids(env):
    cloud, cfg = env
    other = "bbbbbbbb-0000-4000-8000-0000000000ff"
    cloud.put(HAND, notebook(HAND, "Notes", [page(strokes=1)]))
    cloud.put(other, notebook(other, "notes", [page(strokes=1)]))
    cloud.commit()
    run(cfg)
    names = sorted(p.name for p in cfg.handwritten_dir.glob("*.md"))
    assert names == [f"Notes ({HAND[:8]}).md", f"notes ({other[:8]}).md"]


def test_a_human_file_is_never_taken_over(env):
    cloud, cfg = env
    standard(cloud)
    mine = cfg.handwritten_dir / "Sketch.md"
    mine.parent.mkdir(parents=True)
    mine.write_text("my own notes\n")
    run(cfg)
    assert mine.read_text() == "my own notes\n"
    assert notes.read(cfg.handwritten_dir / f"Sketch ({HAND[:8]}).md").fm["rm_doc_id"] == HAND


# ---------------------------------------------------------------- import lane


def importing(cloud: FakeCloud) -> FakeCloud:
    cloud.put(IMPORT, folder(IMPORT, "Import"))
    cloud.put(INBOX_DOC, notebook(INBOX_DOC, "Meeting", [page([(S.PLAIN, "agenda")], strokes=2)], parent=IMPORT))
    cloud.commit()
    return cloud


def test_import_archives_writes_note_then_moves(env):
    cloud, cfg = env
    importing(cloud)
    api = FakeApi(cloud)
    log = run(cfg, api)
    assert not log.errors, log.errors

    [adir] = list((cfg.archive / INBOX_DOC).iterdir())
    manifest = json.loads((adir / "manifest.json").read_text())
    assert manifest["name"] == "Meeting" and manifest["tablet_path"] == "Import"
    with zipfile.ZipFile(adir / "document.rmdoc") as zf:
        assert sorted(zf.namelist()) == sorted(manifest["files"])
    assert (adir / "pages" / "page-01.svg").is_file()

    note = notes.read(cfg.inbox_dir / "Meeting.md")
    assert note.fm["status"] == "needs-transcript" and note.fm["rm_archive"] == str(adir)
    assert "agenda" in note.body and "](Meeting.pages/page-01.svg)" in note.body
    assert manifest["note"] == "inbox/Meeting.md"

    assert api.folders == ["Archive"]
    assert api.moves == [(INBOX_DOC, "Meeting", "dddddddd-0000-4000-8000-00000000000a")]
    # The document is in Archive/ now: nothing left to do, and it is not
    # mirrored either.
    again = run(cfg, api)
    assert again.changes == [] and len(api.moves) == 1
    assert not cfg.handwritten_dir.exists() or not list(cfg.handwritten_dir.rglob("Meeting*"))


def test_import_resumes_after_a_failed_move(env):
    cloud, cfg = env
    importing(cloud)

    class Down(FakeApi):
        def move(self, *a):
            from rm_notes.rmfc import RmfcError

            raise RmfcError("rmfakecloud is down")

    log = run(cfg, Down(cloud))
    assert any("rmfakecloud is down" in e for e in log.errors)
    assert (cfg.inbox_dir / "Meeting.md").is_file()

    api = FakeApi(cloud)
    log = run(cfg, api)
    assert len(api.moves) == 1
    assert not any("archived" in c or "imported" in c for c in log.changes)
    assert len(list(cfg.inbox_dir.glob("*.md"))) == 1


def test_changed_and_reimported_gets_a_new_note(env):
    cloud, cfg = env
    importing(cloud)
    api = FakeApi(cloud)
    run(cfg, api)
    cloud.put(INBOX_DOC, notebook(INBOX_DOC, "Meeting", [page(strokes=5)], parent=IMPORT)).commit()
    run(cfg, api)
    assert sorted(p.name for p in cfg.inbox_dir.glob("*.md")) == ["Meeting (2).md", "Meeting.md"]
    assert len(list((cfg.archive / INBOX_DOC).iterdir())) == 2


# ------------------------------------------------------------------------ cli


def test_gate_reports_each_incident_once(env):
    _, cfg = env
    assert cli.gate(cfg, "errors", ["a"]) == 1
    assert cli.gate(cfg, "errors", ["a"]) == 0
    assert cli.gate(cfg, "errors", ["a", "b"]) == 1
    assert cli.gate(cfg, "errors", []) == 0
    assert cli.gate(cfg, "errors", ["a"]) == 1


def test_check_stale(env, monkeypatch):
    cloud, cfg = env
    standard(cloud)
    assert cli.cmd_check_stale(cfg, days=14) == 0
    monkeypatch.setattr(cli.time, "time", lambda: cloud.sync.joinpath("root").stat().st_mtime + 20 * 86400)
    assert cli.cmd_check_stale(cfg, days=14) == 1
    assert cli.cmd_check_stale(cfg, days=14) == 0


def test_tree_names_every_lane(env, capsys):
    cloud, cfg = env
    standard(cloud)
    importing(cloud)
    assert cli.cmd_tree(cfg, as_json=True) == 0
    rows = {r["id"]: r for r in json.loads(capsys.readouterr().out)["documents"]}
    assert rows[TYPED]["lane"] == "mirror" and rows[TYPED]["path"] == "Work"
    assert rows[INBOX_DOC]["lane"] == "import"
    assert rows[TRASHED]["lane"] == "trash" and rows[TRASHED]["path"] is None
    assert rows[PDF]["lane"] == "skipped" and rows[WORK]["lane"] == "folder"


def test_a_syncthing_conflict_copy_is_not_the_note(env):
    cloud, cfg = env
    standard(cloud)
    run(cfg)
    note = cfg.typed_dir / "Work" / "Plan.md"
    copy = cfg.typed_dir / "Work" / "Plan.sync-conflict-20261129-120000-ABCDEFG.md"
    copy.write_text(note.read_text())
    cloud.put(TYPED, notebook(TYPED, "Plan", [page([(S.PLAIN, "newer")])], parent=WORK)).commit()
    run(cfg)
    assert "newer" in note.read_text()
    assert "newer" not in copy.read_text()
