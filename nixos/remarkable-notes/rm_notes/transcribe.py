"""Handwriting -> text: the seam where a recognition engine plugs in.

No engine ships yet. The local model host is being built for Paperless first,
and the engine is chosen by scoring candidates against real pages of this
handwriting, not before. Until then every page carries the `none` transcript
and notes say `status: no-transcript` / `needs-transcript`.

Whatever lands here must be local-only (the unit's IPAddressDeny already
enforces that for anything but loopback; a tailnet endpoint needs an explicit
IPAddressAllow) and must leave the page image as the primary content: a
transcript is a search index, never a replacement.
"""

from __future__ import annotations

from .render import Page

ENGINE = "none"


def transcribe(page: Page) -> str | None:
    """Text for a page with handwriting, or None when no engine is configured."""
    return None
