"""The route contract of POST /respond — the dialogue model's HTTP front door.

Every test MOCKS the GPU dispatch (`_complete`, an async seam): the Llama-3.1-8B
class is a scale-to-zero GPU container that never wakes in CI, and the mock is an
`AsyncMock` because the handler `await`s the dispatch on the event loop (the
`.remote.aio` pattern the vision client proved). What they pin is the contract
the Phoenix core is built against — the HMAC gate (reused from the vision
sidecar, so the token scheme is identical), the `{"text": ...}` success shape,
that the request's `prompt`/`max_tokens`/`user_id` reach the model, and that a
dispatch failure comes back as a non-200 carrying `{"error": ...}` rather than a
raised 500.
"""

import asyncio
import hashlib
import hmac
import logging
import time
from unittest.mock import AsyncMock, patch

import pytest
from fastapi.testclient import TestClient

from app.config import settings
from app.dialogue.web import _MAX_TOKENS_CEILING, app

_PATH = "/respond"
_REPLY = "A quiet shelf is still a library."


def _make_header(path: str = _PATH) -> dict[str, str]:
    ts = str(int(time.time()))
    message = f"{ts}.POST.{path}".encode()
    token_hex = hmac.new(settings.hmac_secret.encode(), message, hashlib.sha256).hexdigest()
    return {"X-Internal-Token": f"{ts}.{token_hex}"}


def test_respond_returns_text_shape_for_a_valid_signed_request() -> None:
    with (
        patch("app.dialogue.web._complete", new_callable=AsyncMock, return_value=_REPLY) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "What should I read next?", "max_tokens": 64, "user_id": "u-1"},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    assert resp.json() == {"text": _REPLY}
    # The parsed body reached the model — and was actually awaited — in the
    # positional order the handler passes to the dispatch seam.
    model.assert_awaited_once_with("What should I read next?", 64, "u-1", None)


def test_respond_applies_defaults_for_omitted_fields() -> None:
    """`max_tokens` defaults to 256 and `user_id` to null when the caller omits
    them, so the base model answers at the full default window."""
    with (
        patch("app.dialogue.web._complete", new_callable=AsyncMock, return_value=_REPLY) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    model.assert_awaited_once_with("hello", 256, None, None)


def test_respond_threads_the_system_turn_to_the_dispatch() -> None:
    """A `system` field (the coaching + no-verbatim rules) reaches the GPU
    dispatch as its fourth positional arg, so the serve layer can render it as the
    chat template's system turn rather than inlining it into the user text."""
    with (
        patch("app.dialogue.web._complete", new_callable=AsyncMock, return_value=_REPLY) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "link these two books", "system": "COACHING RULES"},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    model.assert_awaited_once_with("link these two books", 256, None, "COACHING RULES")


def test_respond_clamps_an_oversized_max_tokens_request_to_the_ceiling() -> None:
    """A caller asking for a window larger than the ceiling is clamped before the
    dispatch, so one turn's cost and latency stay bounded. The GPU method clamps
    too (defence in depth), but the front door is where the core's request lands."""
    with (
        patch("app.dialogue.web._complete", new_callable=AsyncMock, return_value=_REPLY) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello", "max_tokens": 100_000},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    model.assert_awaited_once_with("hello", _MAX_TOKENS_CEILING, None, None)


def test_warmup_logs_and_swallows_a_dispatch_failure(caplog: pytest.LogCaptureFixture) -> None:
    """A warm-up whose dispatch raises is still swallowed (202, best-effort — the
    author's real turn wakes the model anyway) but the failure is LOGGED rather
    than vanishing silently, so a persistently failing warm-up is visible."""
    with (
        patch(
            "app.dialogue.web._warmup",
            new_callable=AsyncMock,
            side_effect=RuntimeError("dialogue app not found"),
        ),
        TestClient(app) as client,
        caplog.at_level(logging.WARNING),
    ):
        resp = client.post("/warmup", headers=_make_header("/warmup"))

    assert resp.status_code == 202
    assert resp.json()["status"] == "warming"
    assert any("warmup" in record.getMessage() for record in caplog.records)


def test_respond_without_token_returns_401_and_never_dispatches() -> None:
    """HMAC gates /respond exactly as it gates the vision endpoints. The model
    is an AssertionError here, so if auth ever let the request through the test
    would fail on the 401 assertion rather than silently dispatching to the
    GPU."""
    with (
        patch(
            "app.dialogue.web._complete",
            new_callable=AsyncMock,
            side_effect=AssertionError("auth must gate /respond before the model"),
        ) as model,
        TestClient(app) as client,
    ):
        resp = client.post(_PATH, json={"prompt": "hello"})

    assert resp.status_code == 401
    model.assert_not_awaited()


def test_respond_with_unparseable_token_returns_401() -> None:
    with (
        patch("app.dialogue.web._complete", new_callable=AsyncMock, return_value=_REPLY),
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers={"X-Internal-Token": "not-a-valid-token"},
        )

    assert resp.status_code == 401


def test_respond_with_token_signed_for_another_path_returns_401() -> None:
    """A valid signature for a different path is not replayable here — the path
    is part of the signed HMAC message."""
    with (
        patch("app.dialogue.web._complete", new_callable=AsyncMock, return_value=_REPLY),
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers=_make_header("/not-this-path"),
        )

    assert resp.status_code == 401


def test_respond_maps_a_dispatch_failure_to_non_200_with_error() -> None:
    """A GPU dispatch that raises comes back as a non-200 carrying an `error`
    string — not the success `text` shape and not an unstructured 500 — so the
    core can classify and retry it."""
    with (
        patch(
            "app.dialogue.web._complete",
            new_callable=AsyncMock,
            side_effect=RuntimeError(
                "gpu container unavailable: ConnectionError to 10.42.0.7:8000"
            ),
        ),
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers=_make_header(),
        )

    assert resp.status_code != 200
    body = resp.json()
    assert "error" in body
    assert "text" not in body
    # The raised exception's detail must never reach an external caller: the body
    # is a fixed generic message, not the exception's text (which here carries an
    # internal host:port that must not leak).
    assert body["error"] == "gpu container unavailable"
    assert "10.42.0.7" not in body["error"]


def test_health_is_unauthenticated_and_dispatches_no_model() -> None:
    """The core's :dialogue_fuse probe polls /health, so it must answer 200
    WITHOUT a token and WITHOUT waking the GPU (no _complete dispatch)."""
    with (
        patch(
            "app.dialogue.web._complete",
            new_callable=AsyncMock,
            side_effect=AssertionError("/health must never dispatch to the model"),
        ),
        TestClient(app) as client,
    ):
        resp = client.get("/health")

    assert resp.status_code == 200
    body = resp.json()
    assert body["status"] == "ok"
    assert body["service"] == "dialogue"


def test_warmup_dispatches_the_wake_and_returns_202() -> None:
    """The editor's warm-up spawns the GPU wake and returns immediately (202),
    HMAC-gated like /respond — it never blocks on the model load."""
    with (
        patch("app.dialogue.web._warmup", new_callable=AsyncMock) as wake,
        TestClient(app) as client,
    ):
        resp = client.post("/warmup", headers=_make_header("/warmup"))

    assert resp.status_code == 202
    assert resp.json()["status"] == "warming"
    wake.assert_awaited_once()


def test_warmup_requires_hmac_and_does_not_dispatch_unsigned() -> None:
    with (
        patch(
            "app.dialogue.web._warmup",
            new_callable=AsyncMock,
            side_effect=AssertionError("auth must gate /warmup before the dispatch"),
        ),
        TestClient(app) as client,
    ):
        resp = client.post("/warmup")

    assert resp.status_code == 401


def test_respond_returns_warming_when_the_gpu_is_cold() -> None:
    """A dispatch that outlives the warm threshold AND the grace window is read
    as a cold start: the route returns a distinct 503 'warming' with a retry
    estimate (not a 502 failure) and re-triggers the wake so the container keeps
    loading."""

    async def _slow(*_args: object, **_kwargs: object) -> str:
        await asyncio.sleep(0.2)
        return "a late answer"

    with (
        patch("app.dialogue.web._complete", new=_slow),
        patch("app.dialogue.web._warmup", new_callable=AsyncMock) as wake,
        patch("app.dialogue.web._WARMING_THRESHOLD_S", 0.01),
        patch("app.dialogue.web._GENERATION_GRACE_S", 0.01),
        TestClient(app) as client,
    ):
        resp = client.post(_PATH, json={"prompt": "hi"}, headers=_make_header())

    assert resp.status_code == 503
    body = resp.json()
    assert body["error"] == "warming"
    assert body["retry_after_seconds"] > 0
    # The wake was re-fired so the GPU keeps warming despite our cancelled call.
    wake.assert_awaited()


def test_respond_rescues_a_warm_generation_that_overruns_the_threshold(
    caplog: pytest.LogCaptureFixture,
) -> None:
    """A generation that runs past the warm threshold but finishes inside the
    grace window is NOT a cold start: the same in-flight dispatch is held (never
    cancelled and re-run), its text comes back as a plain 200, no wake is
    re-fired, and the overrun is logged so its frequency is visible in the app's
    logs. This is the live failure shape the grace window exists for: a warm
    container generating a retrieval-heavy turn in ~31s was cancelled at the 30s
    line and misreported as warming."""

    dispatches = 0

    async def _overrunning(*_args: object, **_kwargs: object) -> str:
        nonlocal dispatches
        dispatches += 1
        await asyncio.sleep(0.1)
        return _REPLY

    with (
        patch("app.dialogue.web._complete", new=_overrunning),
        patch("app.dialogue.web._warmup", new_callable=AsyncMock) as wake,
        patch("app.dialogue.web._WARMING_THRESHOLD_S", 0.01),
        patch("app.dialogue.web._GENERATION_GRACE_S", 5.0),
        TestClient(app) as client,
        caplog.at_level(logging.WARNING),
    ):
        resp = client.post(_PATH, json={"prompt": "hi"}, headers=_make_header())

    assert resp.status_code == 200
    assert resp.json() == {"text": _REPLY}
    assert dispatches == 1, "the overrun must be HELD, not cancelled and re-dispatched"
    wake.assert_not_awaited()
    assert any("warm threshold" in record.getMessage() for record in caplog.records)


def test_warm_threshold_plus_grace_stays_under_the_core_clients_ceiling() -> None:
    """The front door must answer — text or warming — before the Phoenix core's
    dialogue client stops listening, or every overrun becomes an opaque dropped
    connection instead of a classified response. The core's receive timeout is
    45s (Stacks.AI.ModalDialogueClient.receive_timeout_ms/0 — change that budget
    and this pin together); 40s here leaves 5s for the network hop."""
    from app.dialogue.web import _GENERATION_GRACE_S, _WARMING_THRESHOLD_S

    assert _WARMING_THRESHOLD_S + _GENERATION_GRACE_S <= 40.0
