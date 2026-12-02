#!/bin/bash
# ai-defer — patches Paperless so an "Apply AI suggestions" job WAITS while the
# LLM backend is unreachable instead of failing. The compose entrypoint runs it
# as root before the image's /init, on every container start (a recreate is a
# fresh filesystem, a restart finds it already applied).
#
# Why: the backend is llama-server on the desktop GPU (OpenAI-compatible API),
# which is off or asleep most of the day. Upstream (3.5.1) retries an AI job only on a *timeout*, three times
# over ~7 minutes; a refused connection is not retried at all. Either way a
# document scanned while the desktop sleeps is never named or tagged.
#
# What changes, in the three files below:
#   - a new LLMUnavailableError for "nothing answered": connection refused or
#     reset, and a connect timeout even when the openai client has wrapped it
#     in APITimeoutError (for the Ollama backend also its 503, queue full);
#   - every call first probes the endpoint with one 5s TCP connect, so a
#     sleeping desktop (whose tailnet address blackholes) costs a worker 5s,
#     not the client's retries each waiting out the kernel's SYN timeout; the
#     httpx client's connect timeout is 5s too;
#   - the celery task re-queues itself every PAPERLESS_AI_DEFER_INTERVAL
#     seconds (default 300) for up to PAPERLESS_AI_DEFER_MAX_HOURS (default
#     168), as a retry of the SAME task id, so the task list shows one record
#     per document rather than one per attempt. Timeouts keep upstream's three
#     retries, counted separately (the `deferrals` kwarg).
#
# Each hunk must match the source exactly once, all hunks are checked before
# any file is written, and a file already carrying the new text is left alone
# (a container restart re-runs this). A Paperless bump that moves the code
# makes this exit 1 with the stale hunk named; Paperless still starts, and the
# compose healthcheck is the gate: it greps for the marker and keeps the
# container unhealthy until this applied.
set -euo pipefail

exec python3 - <<'PY'
import pathlib
import py_compile
import sys

SRC = pathlib.Path("/usr/src/paperless/src")
MARK = "BBS ai-defer"

HUNKS = [
    # --- the exception ------------------------------------------------------
    ("paperless_ai/exceptions.py",
     '''class LLMProviderError(Exception):
    """The LLM backend rejected the request."""
''',
     '''class LLMProviderError(Exception):
    """The LLM backend rejected the request."""


class LLMUnavailableError(Exception):
    """BBS ai-defer: the LLM backend could not be reached at all."""
'''),

    # --- the client: classify, and fail the connect fast --------------------
    ("paperless_ai/client.py",
     '''from paperless_ai.exceptions import LLMTimeoutError
''',
     '''from paperless_ai.exceptions import LLMTimeoutError
from paperless_ai.exceptions import LLMUnavailableError
'''),
    ("paperless_ai/client.py",
     '''PLACEHOLDER_API_KEY: Final = "fake"
''',
     '''PLACEHOLDER_API_KEY: Final = "fake"

# BBS ai-defer: a backend that is up answers a connect in milliseconds; one
# that is off never does, and the full request timeout would hold a worker.
BBS_CONNECT_TIMEOUT: Final = 5.0
'''),
    ("paperless_ai/client.py",
     '''                    timeout=self.settings.llm_request_timeout,
                    transport=transport,
''',
     '''                    timeout=httpx.Timeout(
                        self.settings.llm_request_timeout,
                        connect=BBS_CONNECT_TIMEOUT,
                    ),
                    transport=transport,
'''),
    ("paperless_ai/client.py",
     '''                    timeout=self.settings.llm_request_timeout,
                    transport=async_transport,
''',
     '''                    timeout=httpx.Timeout(
                        self.settings.llm_request_timeout,
                        connect=BBS_CONNECT_TIMEOUT,
                    ),
                    transport=async_transport,
'''),
    ("paperless_ai/client.py",
     '''        try:
            yield
        except httpx.TimeoutException as exc:
            raise LLMTimeoutError from exc
        except Exception as exc:
            if self._is_openai_timeout(exc):
                raise LLMTimeoutError from exc
            if self._is_provider_error(exc):
''',
     '''        self._bbs_probe()
        try:
            yield
        except httpx.ConnectTimeout as exc:
            # BBS ai-defer: before the generic timeout — nothing answered.
            raise LLMUnavailableError from exc
        except httpx.TimeoutException as exc:
            raise LLMTimeoutError from exc
        except Exception as exc:
            # A connect timeout is a dark desktop, not a slow model, but the
            # openai client wraps it in APITimeoutError: look at the cause
            # before the timeout test.
            if self._is_connect_timeout(exc):
                raise LLMUnavailableError from exc
            # openai's APITimeoutError subclasses APIConnectionError, so the
            # timeout test must stay before the unavailable one.
            if self._is_openai_timeout(exc):
                raise LLMTimeoutError from exc
            if self._is_unavailable(exc):
                raise LLMUnavailableError from exc
            if self._is_provider_error(exc):
'''),
    ("paperless_ai/client.py",
     '''    def _is_provider_error(self, exc: Exception) -> bool:
''',
     '''    def _bbs_probe(self) -> None:
        # BBS ai-defer: one TCP connect, 5s, before any request. A sleeping
        # desktop's address drops packets, and the openai client — handed a
        # flat request timeout by llama-index — would wait for the kernel to
        # give up on each SYN (about two minutes) on every one of its
        # retries. Nothing answering here means unavailable, at once.
        import socket
        from urllib.parse import urlsplit

        endpoint = urlsplit(self.settings.llm_endpoint or "")
        if not endpoint.hostname:
            return
        port = endpoint.port or (443 if endpoint.scheme == "https" else 80)
        try:
            socket.create_connection((endpoint.hostname, port), timeout=BBS_CONNECT_TIMEOUT).close()
        except OSError as exc:
            raise LLMUnavailableError from exc

    @staticmethod
    def _is_connect_timeout(exc: BaseException) -> bool:
        # BBS ai-defer: anywhere in the cause chain.
        seen = 0
        while exc is not None and seen < 8:
            if isinstance(exc, httpx.ConnectTimeout):
                return True
            exc = exc.__cause__ or exc.__context__
            seen += 1
        return False

    def _is_unavailable(self, exc: Exception) -> bool:
        # BBS ai-defer. ollama-python turns httpx.ConnectError into the
        # builtin ConnectionError; 503 is Ollama's "queue full".
        if isinstance(exc, (httpx.ConnectError, ConnectionError)):
            return True

        if self.settings.llm_backend == LLMBackend.OLLAMA:
            from ollama import ResponseError

            return isinstance(exc, ResponseError) and exc.status_code == 503

        if self.settings.llm_backend == LLMBackend.OPENAI_LIKE:
            from openai import APIConnectionError

            return isinstance(exc, APIConnectionError)

        return False

    def _is_provider_error(self, exc: Exception) -> bool:
'''),

    # --- the task: defer on unavailable -------------------------------------
    ("documents/tasks.py",
     '''from paperless_ai.exceptions import LLMTimeoutError
''',
     '''from paperless_ai.exceptions import LLMTimeoutError
from paperless_ai.exceptions import LLMUnavailableError

# BBS ai-defer: how often a job waiting on an unreachable backend tries again,
# and for how long before it gives up.
import os as _bbs_os

BBS_AI_DEFER_INTERVAL = int(_bbs_os.environ.get("PAPERLESS_AI_DEFER_INTERVAL", "300"))
BBS_AI_DEFER_LIMIT = int(
    float(_bbs_os.environ.get("PAPERLESS_AI_DEFER_MAX_HOURS", "168"))
    * 3600
    // BBS_AI_DEFER_INTERVAL,
)
'''),
    ("documents/tasks.py",
     '''def apply_ai_suggestions(self, action_id: int, document_id: int) -> None:
''',
     '''def apply_ai_suggestions(
    self,
    action_id: int,
    document_id: int,
    deferrals: int = 0,
) -> None:
'''),
    ("documents/tasks.py",
     '''    if not apply_ai_suggestions_to_document(action, document):
        return
''',
     '''    try:
        changed = apply_ai_suggestions_to_document(action, document)
    except LLMUnavailableError as exc:
        # BBS ai-defer: the backend is off, not broken — wait for it.
        if deferrals >= BBS_AI_DEFER_LIMIT:
            logger.error(
                "AI backend unreachable for %s attempts, giving up on document %s",
                deferrals,
                document_id,
            )
            raise
        logger.info(
            "AI backend unreachable, retrying document %s in %ss (attempt %s)",
            document_id,
            BBS_AI_DEFER_INTERVAL,
            deferrals + 1,
        )
        # max_retries = the next retry number, so celery never refuses it;
        # the limit above is the real bound.
        raise self.retry(
            exc=exc,
            args=(),
            kwargs={
                "action_id": action_id,
                "document_id": document_id,
                "deferrals": deferrals + 1,
            },
            countdown=BBS_AI_DEFER_INTERVAL,
            max_retries=self.request.retries + 1,
        )
    except LLMTimeoutError:
        # Upstream's autoretry compares the shared retry counter with 3; the
        # deferrals are in that counter too, so allow 3 on top of them.
        self.override_max_retries = deferrals + 3
        raise

    if not changed:
        return
'''),
]

pending = {}
stale = []
for rel, old, new in HUNKS:
    path = SRC / rel
    text = pending.get(rel, path.read_text())
    if new in text:
        pending.setdefault(rel, text)
        continue
    count = text.count(old)
    if count != 1:
        stale.append(f"{rel}: expected 1 match, found {count}:\n{old}")
        continue
    pending[rel] = text.replace(old, new)

if stale:
    for s in stale:
        print(f"ai-defer: FATAL: stale hunk in {s}", file=sys.stderr)
    sys.exit("ai-defer: FATAL: nothing written; Paperless moved the code — "
             "rebase the hunks in stacks/paperless/ai-defer.sh")

changed = []
for rel, text in pending.items():
    path = SRC / rel
    if path.read_text() != text:
        # Compile from a scratch copy first: a syntax error must not land.
        scratch = pathlib.Path("/tmp") / ("ai-defer-" + rel.replace("/", "_"))
        scratch.write_text(text)
        py_compile.compile(str(scratch), doraise=True)
        scratch.unlink()
        path.write_text(text)
        changed.append(rel)

if changed:
    print(f"ai-defer: CHANGE: patched {', '.join(changed)}")
else:
    print("ai-defer: already patched - no change")
PY
