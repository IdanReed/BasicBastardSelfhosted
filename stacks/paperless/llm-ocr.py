#!/usr/bin/env python3
"""llm-ocr — scans reach Paperless upright and transcribed by the desktop's
vision model, instead of read by Tesseract.

Runs in the Paperless image (pikepdf, Pillow, pdftoppm and httpx are already
there) as uid 1000, beside Paperless. The scan drop (nixos/modules/scan-sftp.nix)
writes into /staging, which Paperless does not watch; this owns the way in.

Each loop:
  1. intake — every settled PDF or image in /staging:
       desktop up:   per page, ask which way up it is (asked again after
                     turning it, until the model says upright), transcribe
                     the upright page, rotate the PDF's pages to match, and
                     upload it tagged `llm-ocr`. The transcription waits in
                     /state until Paperless has the document.
       desktop down: upload it untouched, tagged `llm-ocr-pending`, so it is
                     in Paperless now and transcribed later.
     Anything else (a text file, an office document) is uploaded untouched:
     Paperless reads those itself.
  2. link — a waiting transcription whose document Paperless has consumed
     (found by checksum) replaces the document's text, then the "AI: name
     and tag" workflow runs on it.
  3. pending — while the desktop is up, every `llm-ocr-pending` document is
     transcribed from its stored original (not rotated: a stored file can
     only change through a new version, whose text Paperless would take from
     Tesseract), its tag becomes `llm-ocr`, and the AI workflow runs.

The AI workflow's Document Added trigger skips both tags (paperless-init
sets the filter), so a scan is named once, from the transcription.

Uploads are idempotent by checksum: a crash between upload and cleanup finds
the document and does not upload it again. A scan is never dropped: if
anything but the desktop fails, it goes in as `llm-ocr-pending`.

Decoding: greedy, which copies a typed page digit-for-digit. On a page where
greedy loops (hits the token cap, or repeats itself), that page alone is
retried with llama.cpp's DRY sampler, which breaks loops but also "corrects"
legitimately repeated dates and amounts, so it is never the default.
"""

import base64
import hashlib
import io
import json
import logging
import os
import re
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from urllib.parse import urlparse

import httpx
import pikepdf
from PIL import Image

STAGING = Path(os.environ.get("LLM_OCR_STAGING", "/staging"))
STATE = Path(os.environ.get("LLM_OCR_STATE", "/state"))
PAPERLESS = os.environ.get("LLM_OCR_PAPERLESS_URL", "http://paperless:8000")
LLM = os.environ["LLM_OCR_BASE_URL"].rstrip("/")
MODEL = os.environ["LLM_OCR_MODEL"]
POLL = int(os.environ.get("LLM_OCR_POLL_SECONDS", "15"))
# A staged file untouched this long is a finished upload.
SETTLE = int(os.environ.get("LLM_OCR_SETTLE_SECONDS", "10"))
# Pages render at this resolution; the projector downsamples anyway.
DPI = 150
# A dense typed page is ~1500 tokens; a loop is stopped here.
MAX_TOKENS = 3072
PENDING_ATTEMPTS = 3

WORKFLOW = "AI: name and tag"
TAG_DONE = "llm-ocr"
TAG_PENDING = "llm-ocr-pending"
IMAGE_SUFFIXES = {".png", ".jpg", ".jpeg", ".tif", ".tiff", ".webp"}

log = logging.getLogger("llm-ocr")


class LLMUnavailable(Exception):
    """The desktop's model could not be reached; try again later."""


# --- the model ----------------------------------------------------------------

ORIENT_PROMPT = (
    "Look at this scanned page. Which way is it currently turned? Answer with the "
    "clockwise rotation, in degrees, that would make its text read upright: 0 if it is "
    "already upright, 90 if the text's top currently points left, 180 if it is upside "
    "down, 270 if the text's top currently points right."
)
ORIENT_SCHEMA = {
    "type": "object",
    "properties": {"rotation": {"type": "integer", "enum": [0, 90, 180, 270]}},
    "required": ["rotation"],
    "additionalProperties": False,
}
TRANSCRIBE_PROMPT = (
    "Transcribe all handwritten and printed text on this scanned page, top to bottom "
    "in reading order. Copy it exactly: keep line breaks, spelling, numbers and "
    "symbols. Do not summarize, translate, correct or explain. Never use LaTeX or "
    "Markdown: write math with ordinary characters (for example G=(V,E), u,v in S). "
    "Write [diagram] once for each drawing. Write [illegible] for anything you cannot "
    "read. Output only the transcription."
)
# Only for a page greedy decoding looped on; see the module docstring.
DRY = {
    "repeat_penalty": 1.1,
    "repeat_last_n": 128,
    "dry_multiplier": 0.8,
    "dry_base": 1.75,
    "dry_allowed_length": 2,
    "dry_penalty_last_n": 2048,
}

_llm_host = urlparse(LLM)
_http = httpx.Client(timeout=httpx.Timeout(600.0, connect=5.0))


def llm_up() -> bool:
    """A 5 s TCP connect: a sleeping desktop's address answers nothing."""
    try:
        socket.create_connection(
            (_llm_host.hostname, _llm_host.port or 80), timeout=5
        ).close()
        return True
    except OSError:
        return False


def ask(img: Image.Image, prompt: str, **extra) -> dict:
    buf = io.BytesIO()
    img.save(buf, "PNG")
    body = {
        "model": MODEL,
        "temperature": 0,
        "stream": False,
        "messages": [{
            "role": "user",
            "content": [
                {"type": "text", "text": prompt},
                {"type": "image_url", "image_url": {
                    "url": "data:image/png;base64,"
                    + base64.b64encode(buf.getvalue()).decode()}},
            ],
        }],
        **extra,
    }
    try:
        r = _http.post(f"{LLM}/chat/completions", json=body)
    except httpx.TransportError as e:
        # Refused, blackholed, or gone mid-answer (the desktop slept): all
        # "later". MAX_TOKENS bounds a real answer well inside the timeout.
        raise LLMUnavailable(str(e)) from e
    if r.status_code == 503:  # llama-swap/llama-server still loading or busy
        raise LLMUnavailable("503 from the model endpoint")
    r.raise_for_status()
    return r.json()["choices"][0]


def orientation(img: Image.Image) -> int:
    """Clockwise degrees that make the page upright.

    One answer is not trusted: the model confuses the two sideways cases, so
    the page is turned by its answer and asked again until it says upright.
    """
    total = 0
    for _ in range(4):
        choice = ask(
            img.rotate(-total, expand=True),
            ORIENT_PROMPT,
            max_tokens=32,
            response_format={"type": "json_schema", "json_schema": {
                "name": "orientation", "strict": True, "schema": ORIENT_SCHEMA}},
        )
        r = json.loads(choice["message"]["content"])["rotation"]
        if r == 0:
            return total
        total = (total + r) % 360
    log.warning("orientation did not settle; leaving the page as scanned")
    return 0


_LOOP = re.compile(r"(.{4,80}?)\1{7,}", re.DOTALL)


def looped(text: str) -> bool:
    return bool(_LOOP.search(text[-6000:]))


def cut_loop(text: str) -> str:
    return _LOOP.sub(r"\1", text)


# The model still reaches for TeX now and then; keep the text plain.
_TEX = {
    r"\in": "∈", r"\notin": "∉", r"\cup": "∪", r"\cap": "∩", r"\subseteq": "⊆",
    r"\subset": "⊂", r"\emptyset": "∅", r"\forall": "∀", r"\exists": "∃",
    r"\rightarrow": "→", r"\to": "→", r"\leftarrow": "←", r"\Rightarrow": "⇒",
    r"\Leftarrow": "⇐", r"\leftrightarrow": "↔", r"\nwarrow": "↖", r"\nearrow": "↗",
    r"\swarrow": "↙", r"\searrow": "↘", r"\leq": "≤", r"\le": "≤", r"\geq": "≥",
    r"\ge": "≥", r"\neq": "≠", r"\approx": "≈", r"\cdot": "·", r"\times": "×",
    r"\pm": "±", r"\infty": "∞", r"\ldots": "…", r"\dots": "…", r"\sum": "Σ",
    r"\prod": "Π", r"\sqrt": "√", r"\alpha": "α", r"\beta": "β", r"\gamma": "γ",
    r"\delta": "δ", r"\lambda": "λ", r"\mu": "μ", r"\pi": "π", r"\sigma": "σ",
}
_TEX_RE = re.compile(
    "|".join(re.escape(k) + r"(?![A-Za-z])" for k in sorted(_TEX, key=len, reverse=True))
)


def plain(text: str) -> str:
    text = re.sub(r"\\(?:text|mathrm|mathbf|tilde|hat|bar|overline)\{([^}]*)\}", r"\1", text)
    text = _TEX_RE.sub(lambda m: _TEX[m.group(0)], text)
    text = text.replace("$", "")
    text = re.sub(r"^```[a-z]*\n?|\n?```$", "", text.strip())
    return text.strip()


def transcribe(img: Image.Image) -> str:
    choice = ask(img, TRANSCRIBE_PROMPT, max_tokens=MAX_TOKENS)
    text = choice["message"]["content"] or ""
    if choice.get("finish_reason") == "length" or looped(text):
        log.info("page looped under greedy decoding; retrying it with DRY")
        choice = ask(img, TRANSCRIBE_PROMPT, max_tokens=MAX_TOKENS, **DRY)
        text = choice["message"]["content"] or ""
        if choice.get("finish_reason") == "length" or looped(text):
            text = cut_loop(text) + "\n[transcription cut off]"
    return plain(text)


def pages(path: Path, tmp: Path) -> list[Image.Image]:
    if path.suffix.lower() in IMAGE_SUFFIXES:
        im = Image.open(path)
        frames = []
        for i in range(getattr(im, "n_frames", 1)):
            im.seek(i)
            frames.append(im.convert("RGB"))
        return frames
    subprocess.run(
        ["pdftoppm", "-r", str(DPI), "-png", str(path), str(tmp / "p")],
        check=True, capture_output=True,
    )
    files = sorted(tmp.glob("p-*.png"), key=lambda p: int(p.stem.rsplit("-", 1)[1]))
    return [Image.open(f).convert("RGB") for f in files]


def read(path: Path) -> tuple[list[int], str]:
    """Per-page clockwise rotations, and the transcription of the upright pages."""
    rotations, texts = [], []
    with tempfile.TemporaryDirectory() as tmp:
        for n, img in enumerate(pages(path, Path(tmp)), 1):
            r = orientation(img)
            text = transcribe(img.rotate(-r, expand=True) if r else img)
            rotations.append(r)
            texts.append(text)
            log.info("%s page %d: rotate %d, %d chars", path.name, n, r, len(text))
    return rotations, "\n\n".join(texts)


# --- Paperless ----------------------------------------------------------------

api = httpx.Client(
    base_url=PAPERLESS,
    auth=(os.environ["PAPERLESS_ADMIN_USER"], os.environ["PAPERLESS_ADMIN_PASSWORD"]),
    headers={"Accept": "application/json"},
    timeout=httpx.Timeout(120.0, connect=10.0),
)


def by_name(kind: str, name: str) -> int | None:
    rows = api.get(f"/api/{kind}/", params={"page_size": 1000}).raise_for_status().json()["results"]
    return next((r["id"] for r in rows if r["name"].casefold() == name.casefold()), None)


def by_checksum(sha: str) -> int | None:
    rows = api.get(
        "/api/documents/", params={"checksum__iexact": sha, "fields": "id"}
    ).raise_for_status().json()["results"]
    return rows[0]["id"] if rows else None


def upload(path: Path, name: str, tags: list[int]) -> None:
    sha = sha256(path)
    if by_checksum(sha) is not None:
        log.info("%s is already in Paperless", name)
        return
    with path.open("rb") as f:
        api.post(
            "/api/documents/post_document/",
            files={"document": (name, f)},
            data={"tags": [str(t) for t in tags]},
        ).raise_for_status()
    log.info("uploaded %s%s", name, f" tagged {tags}" if tags else "")


def apply(doc_id: int, text: str, tag_done: int, tag_pending: int, workflow: int) -> None:
    doc = api.get(f"/api/documents/{doc_id}/", params={"fields": "id,tags"}).raise_for_status().json()
    tags = sorted((set(doc["tags"]) - {tag_pending}) | {tag_done})
    api.patch(f"/api/documents/{doc_id}/", json={"content": text, "tags": tags}).raise_for_status()
    api.post("/api/documents/bulk_edit/", json={
        "documents": [doc_id],
        "method": "run_workflow",
        "parameters": {"workflow": workflow},
    }).raise_for_status()
    log.info("document %d: transcription in, AI naming queued", doc_id)


# --- the loop -----------------------------------------------------------------

def sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def settled(path: Path) -> bool:
    return (
        path.is_file()
        and not path.name.startswith(".")
        and time.time() - path.stat().st_mtime >= SETTLE
    )


def intake(ids: dict) -> None:
    for f in sorted(STAGING.iterdir()):
        if not settled(f):
            continue
        suffix = f.suffix.lower()
        if suffix != ".pdf" and suffix not in IMAGE_SUFFIXES:
            upload(f, f.name, [])
            f.unlink()
            continue
        if suffix in IMAGE_SUFFIXES or not llm_up():
            # Images are transcribed after upload (there is no PDF to turn);
            # with the desktop down, everything waits there.
            upload(f, f.name, [ids["pending"]])
            f.unlink()
            continue
        try:
            rotations, text = read(f)
        except LLMUnavailable:
            log.info("desktop went away mid-scan; %s goes in pending", f.name)
            upload(f, f.name, [ids["pending"]])
            f.unlink()
            continue
        except Exception:
            log.exception("could not read %s; it goes in pending", f.name)
            upload(f, f.name, [ids["pending"]])
            f.unlink()
            continue
        out = f
        if any(rotations):
            out = STATE / f"upright-{f.name}"
            with pikepdf.open(f) as pdf:
                for page, r in zip(pdf.pages, rotations):
                    if r:
                        page.rotate(r, relative=True)
                pdf.save(out)
        sha = sha256(out)
        (STATE / f"{sha}.json").write_text(json.dumps(
            {"name": f.name, "text": text, "since": time.time()}))
        upload(out, f.name, [ids["done"]])
        if out != f:
            out.unlink()
        f.unlink()


def link(ids: dict) -> None:
    for rec_path in STATE.glob("*.json"):
        if rec_path.name.startswith("pending-"):
            continue
        rec = json.loads(rec_path.read_text())
        doc_id = by_checksum(rec_path.stem)
        if doc_id is None:
            if time.time() - rec["since"] > 86400:
                log.error("%s never appeared in Paperless; dropping its transcription", rec["name"])
                rec_path.unlink()
            continue
        apply(doc_id, rec["text"], ids["done"], ids["pending"], ids["workflow"])
        rec_path.unlink()


def pending(ids: dict) -> None:
    rows = api.get("/api/documents/", params={
        "tags__id__all": ids["pending"], "fields": "id,original_file_name", "page_size": 25,
    }).raise_for_status().json()["results"]
    attempts_path = STATE / "pending-attempts.json"
    attempts = json.loads(attempts_path.read_text()) if attempts_path.exists() else {}
    for row in rows:
        doc_id = row["id"]
        name = row.get("original_file_name") or f"{doc_id}.pdf"
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / Path(name).name
            with api.stream("GET", f"/api/documents/{doc_id}/download/",
                            params={"original": "true"}) as r:
                r.raise_for_status()
                with src.open("wb") as out:
                    for chunk in r.iter_bytes():
                        out.write(chunk)
            try:
                _, text = read(src)
            except LLMUnavailable:
                return
            except Exception:
                n = attempts.get(str(doc_id), 0) + 1
                attempts[str(doc_id)] = n
                log.exception("document %d: transcription failed (attempt %d)", doc_id, n)
                if n >= PENDING_ATTEMPTS:
                    # Give up on the transcription, not on the document: drop
                    # the tag and let the AI name it from Tesseract's text.
                    doc = api.get(f"/api/documents/{doc_id}/", params={"fields": "id,tags"}).json()
                    api.patch(f"/api/documents/{doc_id}/", json={
                        "tags": [t for t in doc["tags"] if t != ids["pending"]]})
                    api.post("/api/documents/bulk_edit/", json={
                        "documents": [doc_id], "method": "run_workflow",
                        "parameters": {"workflow": ids["workflow"]}})
                    attempts.pop(str(doc_id), None)
                attempts_path.write_text(json.dumps(attempts))
                continue
        apply(doc_id, text, ids["done"], ids["pending"], ids["workflow"])
        attempts.pop(str(doc_id), None)
        attempts_path.write_text(json.dumps(attempts))


def main() -> None:
    logging.basicConfig(
        level=logging.INFO, stream=sys.stdout,
        format="[%(asctime)s] [%(levelname)s] [llm-ocr] %(message)s",
    )
    # httpx logs every request at INFO: a dozen lines a minute of polling.
    logging.getLogger("httpx").setLevel(logging.WARNING)
    missing_said = False
    while True:
        (STATE / ".heartbeat").touch()
        try:
            ids = {
                "done": by_name("tags", TAG_DONE),
                "pending": by_name("tags", TAG_PENDING),
                "workflow": by_name("workflows", WORKFLOW),
            }
            if None in ids.values():
                if not missing_said:
                    log.warning("waiting for paperless-init to create %s", ids)
                    missing_said = True
            else:
                missing_said = False
                intake(ids)
                link(ids)
                if llm_up():
                    pending(ids)
        except httpx.HTTPError as e:
            log.warning("Paperless unreachable or refused (%s); next pass in %ds", e, POLL)
        except Exception:
            log.exception("pass failed; next pass in %ds", POLL)
        time.sleep(POLL)


if __name__ == "__main__":
    main()
