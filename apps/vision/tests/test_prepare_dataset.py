"""Offline tests for the LoRA corpus preparation helpers: the https-only fetch
guard, the OL placeholder-cover rejection, and the font fallback. No network —
`_get` is patched wherever a fetch would occur."""

import io
from unittest.mock import patch

import pytest
from PIL import Image

from app.vision_lora import prepare_dataset


def _png_bytes(size: tuple[int, int]) -> bytes:
    buf = io.BytesIO()
    Image.new("RGB", size, "white").save(buf, format="PNG")
    buf.seek(0)
    return buf.read()


def test_get_refuses_non_https_urls() -> None:
    """The dynamic-scheme (file://) class the semgrep rule flags cannot arise."""
    with pytest.raises(ValueError, match="refusing non-https"):
        prepare_dataset._get("http://example.test/cover.jpg")
    with pytest.raises(ValueError, match="refusing non-https"):
        prepare_dataset._get("file:///etc/passwd")


def test_download_cover_rejects_ol_placeholder() -> None:
    """OL serves a 1x1 placeholder for a missing cover despite a cover_i."""
    with (
        patch.object(prepare_dataset, "_get", return_value=_png_bytes((1, 1))),
        patch.object(prepare_dataset.time, "sleep"),
    ):
        assert prepare_dataset.download_cover(123) is None


def test_download_cover_returns_real_cover() -> None:
    with (
        patch.object(prepare_dataset, "_get", return_value=_png_bytes((120, 180))),
        patch.object(prepare_dataset.time, "sleep"),
    ):
        im = prepare_dataset.download_cover(123)
    assert im is not None
    assert im.size == (120, 180)


def test_download_cover_swallows_fetch_errors() -> None:
    with patch.object(prepare_dataset, "_get", side_effect=OSError("down")):
        assert prepare_dataset.download_cover(123) is None


def test_font_loads() -> None:
    assert prepare_dataset._font(16) is not None
