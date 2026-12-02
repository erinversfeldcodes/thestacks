"""The dialogue model's HTTP front door, served on a light CPU container.

The Phoenix core calls this to generate a writing-assistant reply. It reuses the
EXACT HMAC dependency the vision sidecar uses (`app.services.hmac_auth`), so the
token scheme and the shared `VISION_HMAC_SECRET` match the core's half of the
contract byte for byte. The front door holds no GPU: it dispatches to the
scale-to-zero `DialogueModel` class via `.remote()`, which wakes the GPU on
demand and lets it fall back to zero when the editing session ends.
"""

from __future__ import annotations

import asyncio

from fastapi import Depends, FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel

from app.services.hmac_auth import verify_hmac

_DEFAULT_MAX_TOKENS = 256

# The GPU dispatch failed. 502 rather than 500: the front door is sound, the
# upstream model (a separate scale-to-zero container) is what did not answer, so
# the caller may retry. The body is `{"error": ...}` — the failure shape the
# core's client branches on, distinct from the `{"detail": ...}` an auth
# rejection returns through the shared dependency.
_UPSTREAM_FAILURE_STATUS = 502


class RespondRequest(BaseModel):
    """A single dialogue turn. `max_tokens` caps the generation length and
    defaults to the same value the GPU method does; `user_id` selects a shipped
    LoRA adapter when one exists, and is null for the base-model (RAG-only)
    default."""

    prompt: str
    max_tokens: int = _DEFAULT_MAX_TOKENS
    user_id: str | None = None


class RespondResponse(BaseModel):
    text: str


def _complete(prompt: str, max_tokens: int, user_id: str | None) -> str:
    """Dispatch one completion to the GPU dialogue class.

    Imported lazily so this module — and its unit tests — need neither `modal`
    nor the GPU image to be importable. The call is the blocking Modal dispatch
    the handler runs off the event loop.
    """
    from app.dialogue.serve import DialogueModel

    return str(DialogueModel().complete.remote(prompt, user_id, max_tokens))


app = FastAPI(title="The Stacks Dialogue Service", version="0.1.0")


@app.post(
    "/respond",
    response_model=RespondResponse,
    status_code=200,
    dependencies=[Depends(verify_hmac)],
)
async def respond(body: RespondRequest) -> RespondResponse | JSONResponse:
    """Generate a reply for one dialogue turn. HMAC-gated identically to the
    vision endpoints; the generation runs on the GPU model via `.remote()`,
    offloaded to a worker thread so the blocking dispatch never sits on the ASGI
    event loop.

    On success the body is `{"text": ...}`. A dispatch failure maps to a
    non-200 carrying `{"error": ...}` rather than raising, so the core sees a
    structured error it can classify and retry.
    """
    try:
        text = await asyncio.to_thread(_complete, body.prompt, body.max_tokens, body.user_id)
    except Exception as exc:
        return JSONResponse(status_code=_UPSTREAM_FAILURE_STATUS, content={"error": str(exc)})
    return RespondResponse(text=text)
