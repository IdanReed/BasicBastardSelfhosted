# reMarkable 2

The tablet syncs with rmfakecloud over the tailnet and nothing else: a custom
kernel gives it netfilter and TUN, and an nftables ruleset lets only
Tailscale's own packets leave over Wi-Fi. On the services VM, `rm-notes`
turns its notebooks into plain markdown in the vault Syncthing shares.

| Piece | Where | What |
|---|---|---|
| Lockdown bundle | `remarkable2/`, `nix build .#remarkable2-bundle` | kernel (netfilter + TUN built in), static Tailscale, nft, the local TLS proxy, systemd units, the desktop-side scripts |
| Tailnet policy | `headscale-vps/policy.hujson` | `tag:remarkable` reaches `services-vm:443` only |
| rmfakecloud | `stacks/notes-sync/` | the cloud the tablet syncs with; the blob store rm-notes reads |
| rm-notes | `nixos/modules/remarkable-notes.nix`, `nixos/remarkable-notes/` | the pipeline: a host unit every 5 minutes |
| Syncthing | `stacks/notes-sync/` | folder `vault` (send-receive) and `remarkable-handwritten` (Send Only) |

## Bring-up

The tablet half is [`remarkable2/README.md`](../remarkable2/README.md)'s
install table, run from the desktop with the tablet on the USB cable. Around
it:

| When | Step |
|---|---|
| before the tablet | `nrs-vm` (rm-notes and the secrets it reads), then the push (notes-sync-init's `remarkable-handwritten` folder; check `docker logs notes_sync_init` for its CHANGE lines). Then `nrs-vps` for `tag:remarkable`. |
| before the tablet | on the tablet, turn automatic updates **off** in Settings. On OPNsense: the tablet's MAC may reach the VPS's address and the LAN, nothing else. |
| before `bootstrap.sh ssh` | the `remarkable` SSH identity: the procedure in the repo's CLAUDE.md ("To add identity"), private half by `sopsedit nixos-de/secrets.sops.yaml` |
| after `bootstrap.sh proxy` | rmfakecloud's web UI → Code → Generate; type it on the tablet (Settings → Account) |
| after pairing | create `Import` at the tablet's top level; share `remarkable-handwritten` with each Syncthing peer, Receive Only there |
| check | `sudo rm-notes tree` lists the tablet's notebooks; a note appears in the vault within 5 minutes |

**Revoking the tablet:** `sudo headscale nodes delete -i <id>` on the VPS. That
also cuts off rmfakecloud, which is reachable only over the tailnet; its device
token never expires, and rotating `JWT_SECRET_KEY` would un-pair every tablet.

**Firmware:** pinned in `remarkable2/pin` and never updated from the tablet. An
update replaces the root filesystem, lockdown included — the tablet is stock
again and would reach reMarkable directly. The procedure is the README's
"Firmware updates"; until it has been run, `remarkable-notes-stale` is what
notices a tablet that stopped syncing.

## Folders on the tablet

| Tablet | Vault | Who owns the note |
|---|---|---|
| `Import/` (create it) | `inbox/<name>.md` + `inbox/<name>.pages/`; the original goes to `/mnt/fast/remarkable-archive/<doc id>/<hash>/`, then the notebook moves to `Archive/` on the tablet | you |
| typed text anywhere else | `remarkable/typed/<folder>/<name>.md` | the tablet |
| handwriting anywhere else | `remarkable/handwritten/<folder>/<name>.md` + `<name>.pages/page-NN.svg` | the tablet, read-only |
| `Archive/` (rm-notes creates it), the trash, PDFs, EPUBs | — | — |

- A notebook with both typed text and handwriting lands in both lanes, each
  note linking the other.
- Never hide a notebook in the trash: firmware 3.29 empties it after 30 days,
  and a delete on the tablet deletes from rmfakecloud. `Archive/` is the place.
- Two notebooks with the same name in one folder both get their id's first
  eight characters appended.

## rm-notes

```bash
sudo rm-notes tree                    # every tablet document and its lane, read-only
sudo systemctl start remarkable-notes # a run now (the timer runs one every 5 min)
journalctl -u remarkable-notes        # every write is a `rm-notes: CHANGE:` line
```

- **Never overwrites an edit.** Each note's front matter records the hash of
  the body it wrote (`rm_body_sha256`). If the body no longer matches, the
  tablet's newer version goes beside it as `<name>.rm-update.md`, and ntfy says
  so. Merge by hand and delete the `.rm-update.md`.
- **Never deletes.** A notebook that leaves the tablet keeps its notes, marked
  `status: removed-from-tablet`. A renamed or moved notebook moves its notes,
  unless they were edited.
- **The import lane is one-way.** Archive (written, then hash-checked), inbox
  note, then the move — each step skipped once done, so an interrupted run
  resumes. A notebook moved back into `Import/` unchanged just moves back to
  `Archive/`; a changed one becomes a second note (`<name> (2).md`) and a
  second archive entry.
- **Restoring an original:** upload `document.rmdoc` from its archive entry in
  rmfakecloud's web UI (it is the tablet's own export format), to the root,
  then move it. An upload *into* a folder lands at the root on the tablet
  anyway: rmfakecloud 0.0.31 stores the zip's own `.metadata` and only its
  cache knows the folder; a move rewrites the blob. The upload is refused
  while a notebook with the same id still exists — it only matters once the
  tablet copy has been deleted.
- **No handwriting recognition yet.** Pages carry `<!-- transcript: none -->`
  and notes `status: no-transcript` / `needs-transcript`. The engine plugs into
  `nixos/remarkable-notes/rm_notes/transcribe.py`; changing it re-renders every
  unedited note. Whatever it is must be local: the unit's `IPAddressDeny=any`
  allows loopback only, and a model on another host needs its own
  `IPAddressAllow`.

| `status` | Meaning |
|---|---|
| `mirror` | a typed note in step with the tablet |
| `no-transcript` / `needs-review` | handwriting without / with a machine transcript |
| `unreadable-pages` | a page rmscene cannot parse (not format v6) — pin the firmware, see below |
| `removed-from-tablet` | the notebook is gone from the tablet; the note stays |
| `conflict` | in a `.rm-update.md` only |
| `imported` / `needs-transcript` | an inbox note without / with handwriting |

**Alerts** (ntfy `alerts`, through `notify-failure@`): a run's set of errors,
once per incident; `remarkable-notes-stale` when the tablet has not synced in
14 days — a lapsed tailnet node, a firmware update that wiped the lockdown, a
dead battery.

**The sandbox.** The unit runs as 1000:1000 with no supplementary groups (the
uid rmfakecloud and Syncthing use; idan's own groups include docker),
`ProtectSystem=strict` with write access to its outputs only, and
`IPAddressDeny=any` with loopback allowed. Its one write near rmfakecloud is
the Import move, through rmfakecloud's API on `127.0.0.1:10200`. It refuses to
log in at all until rmfakecloud has an account: rmfakecloud's first login
creates an admin.
