"""/compare and /read-back endpoint tests: the cover-corroboration seam and the
back-cover rescue. Both endpoints are thin mappings over VisionClient — the
tests pin the field coercion (every rescue field is a transcription CLAIM, so
missing/odd-typed values must coerce to safe defaults, never 500)."""

import base64
import hashlib
import hmac
import time
from unittest.mock import AsyncMock

from fastapi.testclient import TestClient

from app.config import settings

_PHOTO = base64.b64encode(b"fake-photo").decode()
_COVER = base64.b64encode(b"fake-cover").decode()


def _make_header(path: str) -> dict[str, str]:
    ts = str(int(time.time()))
    message = f"{ts}.POST.{path}".encode()
    token_hex = hmac.new(settings.hmac_secret.encode(), message, hashlib.sha256).hexdigest()
    return {"X-Internal-Token": f"{ts}.{token_hex}"}


def test_compare_maps_result_fields(client: TestClient) -> None:
    client.app.state.vision_client.compare_covers = AsyncMock(
        return_value={"same_book": True, "confidence": 0.9, "reason": "same title"}
    )
    resp = client.post(
        "/compare",
        json={"photo": _PHOTO, "cover": _COVER},
        headers=_make_header("/compare"),
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["same_book"] is True
    assert body["confidence"] == 0.9
    assert body["reason"] == "same title"


def test_compare_coerces_missing_and_odd_types(client: TestClient) -> None:
    """A malformed model reply coerces to safe defaults rather than erroring."""
    client.app.state.vision_client.compare_covers = AsyncMock(return_value={"confidence": "high"})
    resp = client.post(
        "/compare",
        json={"photo": _PHOTO, "cover": _COVER},
        headers=_make_header("/compare"),
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["same_book"] is False
    assert body["confidence"] == 0.0
    assert body["reason"] == ""


def test_read_back_maps_result_fields(client: TestClient) -> None:
    client.app.state.vision_client.read_back_text = AsyncMock(
        return_value={
            "raw_text": "blurb text",
            "isbn_text": "9781401308773",
            "title": "Dead Poets Society",
            "author": "N. H. Kleinbaum",
        }
    )
    resp = client.post(
        "/read-back",
        json={"image": _PHOTO},
        headers=_make_header("/read-back"),
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["raw_text"] == "blurb text"
    assert body["isbn_text"] == "9781401308773"
    assert body["title"] == "Dead Poets Society"
    assert body["author"] == "N. H. Kleinbaum"


def test_read_back_coerces_empty_reply(client: TestClient) -> None:
    """An empty transcription claim comes back as empty strings, never nulls."""
    client.app.state.vision_client.read_back_text = AsyncMock(return_value={})
    resp = client.post(
        "/read-back",
        json={"image": _PHOTO},
        headers=_make_header("/read-back"),
    )
    assert resp.status_code == 200
    body = resp.json()
    assert body["raw_text"] == ""
    assert body["isbn_text"] == ""
    assert body["title"] == ""
    assert body["author"] == ""
