"""The route contract of POST /respond — the dialogue model's HTTP front door.

Every test MOCKS the GPU dispatch (`_complete`): the Llama-3.1-8B class is a
scale-to-zero GPU container that never wakes in CI. What they pin is the
contract the Phoenix core is built against — the HMAC gate (reused from the
vision sidecar, so the token scheme is identical), the `{"text": ...}` success
shape, that the request's `prompt`/`max_tokens`/`user_id` reach the model, and
that a dispatch failure comes back as a non-200 carrying `{"error": ...}` rather
than a raised 500.
"""

import hashlib
import hmac
import time
from unittest.mock import patch

from fastapi.testclient import TestClient

from app.config import settings
from app.dialogue.web import app

_PATH = "/respond"
_REPLY = "A quiet shelf is still a library."


def _make_header(path: str = _PATH) -> dict[str, str]:
    ts = str(int(time.time()))
    message = f"{ts}.POST.{path}".encode()
    token_hex = hmac.new(settings.hmac_secret.encode(), message, hashlib.sha256).hexdigest()
    return {"X-Internal-Token": f"{ts}.{token_hex}"}


def _fake_complete(prompt: str, max_tokens: int, user_id: str | None) -> str:
    """Deterministic stand-in for the GPU dispatch."""
    return _REPLY


def test_respond_returns_text_shape_for_a_valid_signed_request() -> None:
    with (
        patch("app.dialogue.web._complete", side_effect=_fake_complete) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "What should I read next?", "max_tokens": 64, "user_id": "u-1"},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    assert resp.json() == {"text": _REPLY}
    # The parsed body reached the model in the GPU method's positional order.
    model.assert_called_once_with("What should I read next?", 64, "u-1")


def test_respond_applies_defaults_for_omitted_fields() -> None:
    """`max_tokens` defaults to 256 and `user_id` to null when the caller omits
    them, so the base model answers at the full default window."""
    with (
        patch("app.dialogue.web._complete", side_effect=_fake_complete) as model,
        TestClient(app) as client,
    ):
        resp = client.post(
            _PATH,
            json={"prompt": "hello"},
            headers=_make_header(),
        )

    assert resp.status_code == 200
    model.assert_called_once_with("hello", 256, None)


def test_respond_without_token_returns_401_and_never_dispatches() -> None:
    """HMAC gates /respond exactly as it gates the vision endpoints. The model
    is an AssertionError here, so if auth ever let the request through the test
    would fail on the 401 assertion rather than silently dispatching to the
    GPU."""
    with (
        patch(
            "app.dialogue.web._complete",
            side_effect=AssertionError("auth must gate /respond before the model"),
        ) as model,
        TestClient(app) as client,
    ):
        resp = client.post(_PATH, json={"prompt": "hello"})

    assert resp.status_code == 401
    model.assert_not_called()


def test_respond_with_unparseable_token_returns_401() -> None:
    with (
        patch("app.dialogue.web._complete", side_effect=_fake_complete),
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
        patch("app.dialogue.web._complete", side_effect=_fake_complete),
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
            side_effect=RuntimeError("gpu container unavailable"),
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
    assert "gpu container unavailable" in body["error"]
