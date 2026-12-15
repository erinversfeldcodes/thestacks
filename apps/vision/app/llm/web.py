"""The text-LLM's HTTP front door, served on a light CPU container.

The Phoenix core calls this for the eval judge, source scoring, and book
association. It reuses the EXACT HMAC dependency the vision and dialogue services
use (`app.services.hmac_auth`), so the token scheme and the shared
`VISION_HMAC_SECRET` match the core's half of the contract byte for byte. The
front door holds no GPU: it dispatches to the scale-to-zero `LLMModel` class via
`.remote.aio`, which wakes the GPU on demand and falls back to zero when idle.
"""

from __future__ import annotations

import logging

from fastapi import Depends, FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel

from app.services.hmac_auth import verify_hmac

logger = logging.getLogger(__name__)

_DEFAULT_MAX_TOKENS = 512

# The GPU dispatch failed. 502 rather than 500: the front door is sound, the
# upstream scale-to-zero model is what did not answer, so the caller may retry.
# The body is `{"error": ...}` — the shape the core's client branches on.
_UPSTREAM_FAILURE_STATUS = 502

# A fixed, caller-safe failure message. The raised exception is logged
# server-side; it is never placed in the response body, which would leak internal
# detail (hostnames, stack frames) to an external caller.
_UPSTREAM_FAILURE_MESSAGE = "gpu container unavailable"


class CompleteRequest(BaseModel):
    """A single text completion. `max_tokens` caps the generation length."""

    prompt: str
    max_tokens: int = _DEFAULT_MAX_TOKENS


class CompleteResponse(BaseModel):
    text: str


async def _complete(prompt: str, max_tokens: int) -> str:
    """Dispatch one completion to the DEPLOYED GPU `LLMModel` class.

    `modal`/`os` are imported lazily so this module — and the unit tests that
    patch this seam — need neither `modal` nor the GPU image to be importable.
    Mirrors the dialogue seam: `modal.Cls.from_name` resolves a HYDRATED handle
    to the already-running deployed app (its name is in this container's env via
    serve.py), and `.remote.aio` awaits the dispatch on the ASGI event loop,
    where the Modal client is hydrated.
    """
    import os

    import modal

    model = modal.Cls.from_name(os.environ.get("LLM_APP_NAME", "stacks-llm"), "LLMModel")
    result = await model().complete.remote.aio(prompt, max_tokens)
    return str(result)


app = FastAPI(title="The Stacks Text-LLM Service", version="0.1.0")


@app.post(
    "/complete",
    response_model=CompleteResponse,
    status_code=200,
    dependencies=[Depends(verify_hmac)],
)
async def complete(body: CompleteRequest) -> CompleteResponse | JSONResponse:
    """Generate a completion. HMAC-gated identically to the vision/dialogue
    endpoints; generation runs on the deployed GPU model via `.remote.aio`,
    awaited on the ASGI event loop so the hydrated Modal client dispatches.

    On success the body is `{"text": ...}`. A dispatch failure maps to a non-200
    carrying `{"error": ...}` rather than raising, so the core sees a structured
    error it can classify and retry. Unlike the interactive dialogue door there
    is no warming/countdown path — a judge or worker is a batch caller that can
    wear a full cold start.
    """
    try:
        text = await _complete(body.prompt, body.max_tokens)
    except Exception:
        logger.exception("text-LLM dispatch failed")
        return JSONResponse(
            status_code=_UPSTREAM_FAILURE_STATUS,
            content={"error": _UPSTREAM_FAILURE_MESSAGE},
        )
    return CompleteResponse(text=text)


@app.get("/health")
def health() -> dict[str, str]:
    """Liveness of the text-LLM FRONT DOOR. CPU-only: no GPU dispatch, so the
    core's circuit-breaker probe can poll it without warming the scale-to-zero
    model. Unauthenticated and content-free, mirroring the sibling services."""
    return {"status": "ok", "service": "llm"}
