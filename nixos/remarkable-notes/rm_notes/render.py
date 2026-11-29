"""One notebook page (.rm, format v6) -> typed markdown + an SVG of the page.

rmscene extracts the TYPED text (keyboard or Type Folio) with its paragraph
styles; handwriting comes out as strokes, which this module only draws. Turning
strokes into words is a separate engine (transcribe.py), deliberately not here.
"""

from __future__ import annotations

import io
from dataclasses import dataclass

from rmc.exporters.svg import tree_to_svg
from rmscene import read_tree
from rmscene import scene_items as si
from rmscene.text import TextDocument

# Firmware 3.x writes v6. Earlier versions differ wholesale and rmscene cannot
# read them; such a page is reported, never guessed at.
V6_HEADER = b"reMarkable .lines file, version=6"

_LIST_STYLES = {
    si.ParagraphStyle.BULLET: "- ",
    si.ParagraphStyle.BULLET2: "  - ",
    si.ParagraphStyle.CHECKBOX: "- [ ] ",
    si.ParagraphStyle.CHECKBOX_CHECKED: "- [x] ",
}
# BOLD is the tablet's "subheading" paragraph style.
_HEADING_STYLES = {
    si.ParagraphStyle.HEADING: "# ",
    si.ParagraphStyle.BOLD: "## ",
}


@dataclass
class Page:
    number: int
    page_id: str
    blob: str | None
    typed: str = ""
    strokes: int = 0
    svg: str | None = None
    error: str | None = None

    @property
    def blank(self) -> bool:
        return not (self.typed or self.strokes or self.error)


def _span(text: str, props: dict) -> str:
    # Bold/italic markers cannot wrap leading or trailing spaces in markdown.
    core = text.strip()
    if not core:
        return text
    lead = text[: len(text) - len(text.lstrip())]
    trail = text[len(text.rstrip()) :]
    if props.get("font-weight") == "bold":
        core = f"**{core}**"
    if props.get("font-style") == "italic":
        core = f"*{core}*"
    return lead + core + trail


def typed_markdown(text: si.Text) -> str:
    """Paragraphs as markdown: list items stay together, everything else is
    its own block, and empty paragraphs (the tablet's blank lines) collapse."""
    blocks: list[str] = []
    in_list = False
    for para in TextDocument.from_scene_item(text).contents:
        body = "".join(_span(s.s, s.properties) for s in para.contents).rstrip()
        style = para.style.value
        if style in _LIST_STYLES:
            line = _LIST_STYLES[style] + body
            if in_list:
                blocks[-1] += "\n" + line
            else:
                blocks.append(line)
            in_list = True
            continue
        in_list = False
        if not body.strip():
            continue
        blocks.append(_HEADING_STYLES.get(style, "") + body)
    return "\n\n".join(blocks)


def render_page(number: int, page_id: str, blob: str | None, data: bytes | None) -> Page:
    page = Page(number, page_id, blob)
    if data is None:
        # A page nobody has written on has no .rm file at all.
        return page
    if not data.startswith(V6_HEADER):
        head = data[:43].decode("ascii", "replace").strip()
        page.error = f"unsupported page format ({head!r}); only v6 (firmware 3.x) is read"
        return page
    try:
        tree = read_tree(io.BytesIO(data))
        if tree.root_text is not None:
            page.typed = typed_markdown(tree.root_text)
        page.strokes = sum(1 for item in tree.walk() if isinstance(item, si.Line))
        if page.strokes or page.typed:
            out = io.StringIO()
            tree_to_svg(tree, out)
            page.svg = out.getvalue()
    except Exception as exc:  # rmscene raises bare assertions on odd blocks
        page.error = f"page did not parse: {type(exc).__name__}: {exc}"
        page.typed, page.strokes, page.svg = "", 0, None
    return page
