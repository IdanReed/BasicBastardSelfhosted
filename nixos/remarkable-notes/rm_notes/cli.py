"""rm-notes run | check-stale.

Configuration is the environment (the NixOS module sets it):

    RM_NOTES_DATA           rmfakecloud's data dir (read-only)
    RM_NOTES_EMAIL_FILE     file holding the rmfakecloud account's email
    RM_NOTES_PASSWORD_FILE  file holding its password (the import lane's moves)
    RM_NOTES_VAULT          the markdown vault Syncthing shares
    RM_NOTES_ARCHIVE        where imported originals are kept, forever
    RM_NOTES_STATE          the unit's state dir (caches and alert stamps)
    RM_NOTES_RMFC_URL       rmfakecloud's loopback publish
    RM_NOTES_NTFY_URL       ntfy topic URL for conflict notices (optional)
    RM_NOTES_IMPORT_FOLDER  top-level tablet folder for the import lane
    RM_NOTES_ARCHIVE_FOLDER top-level tablet folder imported documents move to

`tree` is read-only and safe to run any time; `run` belongs to the systemd
unit, whose sandbox is part of the contract.

Exit status follows the fleet's alert-on-change rule: 1 only when the set of
problems differs from the one last reported, so systemd's OnFailure pages once
per incident instead of on every five-minute run.
"""

from __future__ import annotations

import argparse
import fcntl
import hashlib
import json
import os
import sys
import time
import urllib.request
from pathlib import Path

from .notes import Log
from .pipeline import Config, Pipeline
from .rmfc import RmfcError
from .store import Store, StoreError


def _env(name: str, default: str | None = None) -> str:
    value = os.environ.get(name, default)
    if value is None:
        sys.exit(f"rm-notes: {name} is not set")
    return value


def config() -> Config:
    email_file = os.environ.get("RM_NOTES_EMAIL_FILE")
    email = Path(email_file).read_text().strip() if email_file else _env("RM_NOTES_EMAIL")
    password = os.environ.get("RM_NOTES_PASSWORD_FILE")
    return Config(
        data_dir=Path(_env("RM_NOTES_DATA", "/mnt/fast/rmfakecloud/data")),
        email=email,
        vault=Path(_env("RM_NOTES_VAULT", "/mnt/fast/vault")),
        archive=Path(_env("RM_NOTES_ARCHIVE", "/mnt/fast/remarkable-archive")),
        state_dir=Path(_env("RM_NOTES_STATE", "/var/lib/remarkable-notes")),
        rmfc_url=_env("RM_NOTES_RMFC_URL", "http://127.0.0.1:10200"),
        password_file=Path(password) if password else None,
        ntfy_url=os.environ.get("RM_NOTES_NTFY_URL") or None,
        import_folder=_env("RM_NOTES_IMPORT_FOLDER", "Import"),
        archive_folder=_env("RM_NOTES_ARCHIVE_FOLDER", "Archive"),
    )


def notify(cfg: Config, title: str, body: str) -> None:
    if not cfg.ntfy_url:
        return
    req = urllib.request.Request(
        cfg.ntfy_url,
        data=body[:3000].encode(),
        method="POST",
        headers={"Title": title, "Tags": "memo"},
    )
    try:
        urllib.request.urlopen(req, timeout=20).close()
    except OSError as exc:
        print(f"rm-notes: ntfy notification failed: {exc}", flush=True)


def gate(cfg: Config, name: str, problems: list[str]) -> int:
    """1 when `problems` is new, 0 when it is empty or already reported."""
    stamp = cfg.state_dir / f"{name}.reported"
    if not problems:
        if stamp.exists():
            print(f"rm-notes: {name}: recovered", flush=True)
            stamp.unlink()
        return 0
    signature = hashlib.sha256("\n".join(sorted(problems)).encode()).hexdigest()
    if stamp.is_file() and stamp.read_text() == signature:
        print(f"rm-notes: {name}: unchanged since the last report", flush=True)
        return 0
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    stamp.write_text(signature)
    return 1


def cmd_run(cfg: Config, force: bool) -> int:
    cfg.state_dir.mkdir(parents=True, exist_ok=True)
    with open(cfg.state_dir / "lock", "w") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            print("rm-notes: another run is in progress", flush=True)
            return 0
        log = Log()
        # The unit drops to 1000:1000 with no supplementary groups; saying so
        # is what lets the suite check it rather than trust the unit file.
        log.info(f"running as uid={os.getuid()} gid={os.getgid()} groups={sorted(os.getgroups())}")
        try:
            Pipeline(cfg, log).run(force=force)
        except (StoreError, RmfcError, OSError, ValueError) as exc:
            log.error(f"run failed: {exc}")
        if log.conflicts:
            notify(cfg, "reMarkable: an edited note was kept", "\n".join(log.conflicts))
        print(f"rm-notes: done: {len(log.changes)} changes, {len(log.errors)} errors", flush=True)
        return gate(cfg, "errors", log.errors)


def cmd_check_stale(cfg: Config, days: float) -> int:
    try:
        store = Store(cfg.data_dir, Store.find_user(cfg.data_dir, cfg.email))
        mtime = store.root_path().stat().st_mtime
    except (StoreError, FileNotFoundError):
        print("rm-notes: no tablet has synced yet; nothing can be stale", flush=True)
        return gate(cfg, "stale", [])
    age = (time.time() - mtime) / 86400
    if age <= days:
        print(f"rm-notes: last tablet sync {age:.1f} days ago", flush=True)
        return gate(cfg, "stale", [])
    # The date, not the age: the message must stay the same while the
    # incident lasts, or every daily check would page again.
    since = time.strftime("%Y-%m-%d", time.gmtime(mtime))
    print(f"rm-notes: STALE: no tablet sync since {since} ({age:.0f} days)", flush=True)
    return gate(cfg, "stale", [f"no tablet sync since {since}"])


def cmd_tree(cfg: Config, as_json: bool) -> int:
    """What the pipeline sees, read-only: every document and its lane."""
    pipeline = Pipeline(cfg, Log(sys.stderr))
    pipeline.store = Store(cfg.data_dir, Store.find_user(cfg.data_dir, cfg.email))
    pipeline.docs, problems = pipeline.store.docs()
    rows = []
    for doc_id, (lane, chain) in pipeline.lanes().items():
        doc = pipeline.docs[doc_id]
        rows.append(
            {
                "id": doc.id,
                "name": doc.name,
                "parent": doc.parent,
                "path": "/".join(f.name for f in chain) if chain is not None else None,
                "type": "folder" if doc.is_folder else (doc.file_type or "notebook"),
                "pages": 0 if doc.is_folder else len(doc.page_ids()),
                "lane": lane,
            }
        )
    rows.sort(key=lambda r: ((r["path"] or "￿"), r["name"]))
    if as_json:
        print(json.dumps({"root": pipeline.store.root_hash(), "documents": rows, "problems": problems}, indent=2))
    else:
        for r in rows:
            where = r["path"] if r["path"] is not None else "(trash)"
            print(f"{r['lane']:<9} {r['type']:<9} {r['pages']:>3}p  {where}/{r['name']}  [{r['id']}]")
        for p in problems:
            print(f"problem: {p}", file=sys.stderr)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="rm-notes")
    sub = parser.add_subparsers(dest="cmd", required=True)
    run = sub.add_parser("run", help="one pass over the tablet's documents")
    run.add_argument("--force", action="store_true", help="ignore the unchanged-root shortcut")
    stale = sub.add_parser("check-stale", help="fail when the tablet has not synced in a while")
    stale.add_argument("--days", type=float, default=14)
    tree = sub.add_parser("tree", help="list every tablet document and its lane (read-only)")
    tree.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)

    cfg = config()
    if args.cmd == "run":
        return cmd_run(cfg, args.force)
    if args.cmd == "tree":
        return cmd_tree(cfg, args.json)
    return cmd_check_stale(cfg, args.days)


if __name__ == "__main__":
    sys.exit(main())
