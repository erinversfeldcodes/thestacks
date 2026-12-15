"""The dialogue model's HTTP front door, served on a light CPU container.

The Phoenix core calls this to generate a writing-assistant reply. It reuses the
EXACT HMAC dependency the vision sidecar uses (`app.services.hmac_auth`), so the
token scheme and the shared `VISION_HMAC_SECRET` match the core's half of the
contract byte for byte. The front door holds no GPU: it dispatches to the
scale-to-zero `DialogueModel` class via `.remote.aio`, which wakes the GPU on
demand and lets it fall back to zero when the editing session ends.
"""

from __future__ import annotations

import asyncio
import logging

from fastapi import Depends, FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel

from app.services.hmac_auth import verify_hmac

logger = logging.getLogger(__name__)

_DEFAULT_MAX_TOKENS = 256
# A hard ceiling on the generation window a caller may request, mirrored on the
# GPU method (serve.py). A caller asking for a huge window would otherwise make
# one warm turn run long and bill for it; the front door clamps before dispatch.
# Set above the core's coaching-answer window so a normal turn is never truncated.
_MAX_TOKENS_CEILING = 1024

# The GPU dispatch failed. 502 rather than 500: the front door is sound, the
# upstream model (a separate scale-to-zero container) is what did not answer, so
# the caller may retry. The body is `{"error": ...}` — the failure shape the
# core's client branches on, distinct from the `{"detail": ...}` an auth
# rejection returns through the shared dependency.
_UPSTREAM_FAILURE_STATUS = 502

# A fixed, caller-safe failure message. The raised exception is logged
# server-side; it is never placed in the response body, which would leak internal
# detail (hostnames, stack frames) to an external caller.
_UPSTREAM_FAILURE_MESSAGE = "gpu container unavailable"

# A warm A10G answers a 256-token turn in a few seconds; a cold one pays a
# minute-plus model load. So if `/respond` has not answered within this budget,
# the GPU is almost certainly cold-starting rather than slow — return a distinct
# "warming" status (not a hard failure) and an estimate of when to retry, so the
# caller shows a countdown instead of hanging on the full cold start.
_WARMING_THRESHOLD_S = 30.0
_WARMING_STATUS = 503
_COLD_START_ESTIMATE_S = 120


class RespondRequest(BaseModel):
    """A single dialogue turn. `max_tokens` caps the generation length and
    defaults to the same value the GPU method does. `user_id` is carried for
    telemetry (and the deferred per-user adapter); it no longer selects an
    adapter — the shared platform adapter (the voice layer) serves every user
    when the ship-gate has cleared it, else the base model (RAG-only default).
    `system` is the optional system-role turn (the coaching + no-verbatim rules)
    rendered through the model's chat template; null for callers (e.g. query
    planning) that send a bare user turn."""

    prompt: str
    max_tokens: int = _DEFAULT_MAX_TOKENS
    user_id: str | None = None
    system: str | None = None


class RespondResponse(BaseModel):
    text: str


async def _complete(
    prompt: str, max_tokens: int, user_id: str | None, system: str | None = None
) -> str:
    """Dispatch one completion to the DEPLOYED GPU dialogue class.

    `modal`/`os` are imported lazily so this module — and the unit tests that
    patch this seam — need neither `modal` nor the GPU image to be importable.

    This mirrors `app/services/vision_client.py`, the proven web→GPU seam, and
    the two choices that make a cross-container dispatch actually work were both
    learned here the hard way:

      * `modal.Cls.from_name` resolves a HYDRATED handle to the already-running
        deployed app (its name is baked into this container's env by serve.py).
        Importing and instantiating `DialogueModel` from serve.py instead binds
        to a fresh, non-running `modal.App`, and Modal then raises "Function has
        not been hydrated ... the App it is defined on is not running".
      * `.remote.aio` AWAITS the dispatch on the ASGI event loop, where the
        Modal client is hydrated. The sync `.remote` run off the loop in a
        worker thread has no hydrated client and fails the same way.
    """
    import os

    import modal

    model = modal.Cls.from_name(
        os.environ.get("DIALOGUE_APP_NAME", "stacks-dialogue"), "DialogueModel"
    )
    result = await model().complete.remote.aio(prompt, user_id, max_tokens, system)
    return str(result)


async def _warmup() -> None:
    """Fire-and-forget wake of the GPU model. Uses the SAME hydrated-handle seam
    as `_complete` (`modal.Cls.from_name` + an awaited dispatch on the event
    loop), but `.spawn` enqueues `ready/0` and returns a handle WITHOUT waiting
    for the container to finish loading — so the HTTP warm-up answers in
    milliseconds while the model loads in the background."""
    import os

    import modal

    model = modal.Cls.from_name(
        os.environ.get("DIALOGUE_APP_NAME", "stacks-dialogue"), "DialogueModel"
    )
    await model().ready.spawn.aio()


async def _warmup_best_effort() -> None:
    """Fire the GPU wake and swallow any dispatch failure — the author's real turn
    wakes the model regardless — but LOG it. A warm-up that keeps failing (a
    misconfigured app name, a Modal outage) is otherwise invisible: the front door
    still answers 202 and the reader just silently pays every cold start."""
    try:
        await _warmup()
    except Exception:
        logger.warning("dialogue warmup dispatch suppressed", exc_info=True)


def _clamp_max_tokens(requested: int) -> int:
    """Bound the generation window a caller may request to `_MAX_TOKENS_CEILING`,
    so one turn's cost and latency stay bounded. `max(1, …)` keeps a zero or
    negative request from asking the model for no tokens at all."""
    return max(1, min(requested, _MAX_TOKENS_CEILING))


app = FastAPI(title="The Stacks Dialogue Service", version="0.1.0")


@app.post("/warmup", status_code=202, dependencies=[Depends(verify_hmac)])
async def warmup() -> JSONResponse:
    """Wake the scale-to-zero GPU so a later turn is warm. HMAC-gated like
    `/respond`. Best-effort: a dispatch failure is swallowed — the author's real
    turn would wake the model anyway — and the body is always a 202 `warming`."""
    await _warmup_best_effort()
    return JSONResponse(status_code=202, content={"status": "warming"})


@app.post(
    "/respond",
    response_model=RespondResponse,
    status_code=200,
    dependencies=[Depends(verify_hmac)],
)
async def respond(body: RespondRequest) -> RespondResponse | JSONResponse:
    """Generate a reply for one dialogue turn. HMAC-gated identically to the
    vision endpoints; the generation runs on the deployed GPU model via
    `.remote.aio`, awaited on the ASGI event loop so the hydrated Modal client
    is the one that dispatches.

    On success the body is `{"text": ...}`. A dispatch failure maps to a
    non-200 carrying `{"error": ...}` rather than raising, so the core sees a
    structured error it can classify and retry.
    """
    try:
        text = await asyncio.wait_for(
            _complete(body.prompt, _clamp_max_tokens(body.max_tokens), body.user_id, body.system),
            timeout=_WARMING_THRESHOLD_S,
        )
    except TimeoutError:
        # Too slow to be a warm turn → the GPU is cold-starting. Our dispatch was
        # just cancelled, so re-trigger the wake (fire-and-forget) to keep the
        # container loading, and tell the caller it is WARMING with a retry
        # estimate — distinct from a hard failure, so the UI counts down instead
        # of showing an error.
        await _warmup_best_effort()
        return JSONResponse(
            status_code=_WARMING_STATUS,
            content={"error": "warming", "retry_after_seconds": _COLD_START_ESTIMATE_S},
        )
    except Exception:
        logger.exception("dialogue dispatch failed")
        return JSONResponse(
            status_code=_UPSTREAM_FAILURE_STATUS,
            content={"error": _UPSTREAM_FAILURE_MESSAGE},
        )
    return RespondResponse(text=text)


@app.get("/health")
def health() -> dict[str, str]:
    """Liveness of the dialogue FRONT DOOR. CPU-only: it runs no GPU dispatch and
    reads no corpus text, so the core's `:dialogue_fuse` circuit-breaker probe can
    poll it without warming the scale-to-zero model or touching the author's
    writing. Unauthenticated and content-free, mirroring the vision sidecar's
    `/health` the core already probes."""
    return {"status": "ok", "service": "dialogue"}
