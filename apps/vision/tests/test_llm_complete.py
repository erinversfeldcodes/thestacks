"""The route contract of POST /complete — the text-LLM's HTTP front door.

Mirrors test_dialogue_respond.py: the GPU dispatch (`_complete`, an async seam)
is MOCKED because the LLMModel class is a scale-to-zero GPU container that never
wakes in CI. What these pin is the contract the Phoenix core's ModalLLMClient is
built against — the shared HMAC gate (identical token scheme to the vision and
dialogue doors), the `{"text": ...}` success shape, that `prompt`/`max_tokens`
reach the model, and that a dispatch failure comes back as a 502 carrying
`{"error": ...}` rather than a raised 500. Unlike the interactive dialogue door
there is no warming/countdown path — a judge or worker is a batch caller that
wears a full cold start.
"""

import hashlib
import hmac
import time
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from app.config import settings
from app.llm.web import app

_PATH = "/complete"
_REPLY = "A measured verdict."


def _make_header(path: str = _PATH) -> dict[str, str]:
    ts = str(int(time.time()))
    message = f"{ts}.POST.{path}".encode()
    token_hex = hmac.new(settings.hmac_secret.encode(), message, hashlib.sha256).hexdigest()
    return {"X-Internal-Token": f"{ts}.{token_hex}"}


def test_complete_returns_text_shape_for_a_valid_signed_request() -> None:
    with (
        patch("app.llm.web._complete", new_callable=AsyncMock, return_value=_REPLY) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "Grade this answer.", "max_tokens": 64},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    assert resp.json() == {"text": _REPLY}
    # The parsed body reached the model — and was awaited — in positional order.
    model.assert_awaited_once_with("Grade this answer.", 64)


def test_complete_defaults_max_tokens_when_omitted() -> None:
    """`max_tokens` defaults to 512 when the caller omits it — the batch window a
    judge/worker completion runs at."""
    with (
        patch("app.llm.web._complete", new_callable=AsyncMock, return_value=_REPLY) as model,
        TestClient(app) as client,
    ):
        resp = client.post(_PATH, json={"prompt": "hello"}, headers=_make_header())

    assert resp.status_code == 200
    model.assert_awaited_once_with("hello", 512)


def test_complete_without_token_returns_401_and_never_dispatches() -> None:
    with (
        patch(
            "app.llm.web._complete",
            new_callable=AsyncMock,
            side_effect=AssertionError("auth must gate /complete before the model"),
        ) as model,
        TestClient(app) as client,
    ):
        resp = client.post(_PATH, json={"prompt": "hello"})

    assert resp.status_code == 401
    model.assert_not_awaited()


def test_complete_with_unparseable_token_returns_401() -> None:
    with (
        patch("app.llm.web._complete", new_callable=AsyncMock, return_value=_REPLY),
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers={"X-Internal-Token": "not-a-valid-token"},
        )

    assert resp.status_code == 401


def test_complete_with_token_signed_for_another_path_returns_401() -> None:
    """A valid signature for a different path is not replayable — the path is part
    of the signed HMAC message."""
    with (
        patch("app.llm.web._complete", new_callable=AsyncMock, return_value=_REPLY),
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers=_make_header("/not-this-path"),
        )

    assert resp.status_code == 401


def test_complete_maps_a_dispatch_failure_to_502_with_error() -> None:
    """A GPU dispatch that raises comes back as a 502 carrying an `error` string —
    not the success `text` shape and not an unstructured 500 — so the core can
    classify and retry it."""
    with (
        patch(
            "app.llm.web._complete",
            new_callable=AsyncMock,
            side_effect=RuntimeError(
                "gpu container unavailable: ConnectionError to 10.42.0.7:8000"
            ),
        ),
        TestClient(app) as client,
    ):
        resp = client.post(_PATH, json={"prompt": "hello"}, headers=_make_header())

    assert resp.status_code == 502
    body = resp.json()
    assert "error" in body
    assert "text" not in body
    # The raised exception's detail must never reach an external caller: the body
    # is a fixed generic message, not the exception's text (which here carries an
    # internal host:port that must not leak).
    assert body["error"] == "gpu container unavailable"
    assert "10.42.0.7" not in body["error"]


def test_health_is_unauthenticated_and_dispatches_no_model() -> None:
    """The core's circuit-breaker probe polls /health, so it must answer 200
    WITHOUT a token and WITHOUT waking the GPU (no _complete dispatch)."""
    with (
        patch(
            "app.llm.web._complete",
            new_callable=AsyncMock,
            side_effect=AssertionError("/health must never dispatch to the model"),
        ),
        TestClient(app) as client,
    ):
        resp = client.get("/health")

    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "ok"
    assert body["service"] == "llm"
