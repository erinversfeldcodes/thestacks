from collections.abc import AsyncGenerator
from unittest.mock import AsyncMock, MagicMock, patch

import pytest
from fastapi import HTTPException

from app.services.vision_client import VisionClient

_VALID_IMAGE = "dGVzdA=="  # base64("test")


@pytest.fixture
async def client() -> AsyncGenerator[VisionClient, None]:
    c = VisionClient()
    yield c
    await c.close()


def _make_modal_mock(return_value: dict[str, object]) -> MagicMock:
    """Build a mock modal.Cls handle whose method.remote.aio() returns return_value."""
    aio_mock = AsyncMock(return_value=return_value)
    method_mock = MagicMock()
    method_mock.remote.aio = aio_mock
    instance_mock = MagicMock()
    instance_mock.extract = method_mock
    instance_mock.classify = method_mock
    cls_mock = MagicMock(return_value=instance_mock)
    return cls_mock


async def test_extract_returns_dict(client: VisionClient) -> None:
    """Successful Modal call returns the result dict directly."""
    cls_mock = _make_modal_mock({"books": [{"title": "Test Book", "author": "Test Author"}]})
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.extract([_VALID_IMAGE])
    assert "books" in result
    books = result["books"]
    assert isinstance(books, list)
    assert books[0]["title"] == "Test Book"


async def test_classify_returns_dict(client: VisionClient) -> None:
    """Successful Modal call returns the result dict directly."""
    cls_mock = _make_modal_mock({"classification": "book", "confidence": 0.95})
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.classify(_VALID_IMAGE)
    assert result["classification"] == "book"
    assert result["confidence"] == 0.95


async def test_extract_timeout_returns_504(client: VisionClient) -> None:
    """Modal timeout surfaces as 504."""
    aio_mock = AsyncMock(side_effect=TimeoutError())
    method_mock = MagicMock()
    method_mock.remote.aio = aio_mock
    instance_mock = MagicMock()
    instance_mock.extract = method_mock
    cls_mock = MagicMock(return_value=instance_mock)

    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.extract([_VALID_IMAGE])
    assert exc_info.value.status_code == 504


async def test_classify_timeout_returns_504(client: VisionClient) -> None:
    """Modal timeout on classify surfaces as 504."""
    aio_mock = AsyncMock(side_effect=TimeoutError())
    method_mock = MagicMock()
    method_mock.remote.aio = aio_mock
    instance_mock = MagicMock()
    instance_mock.classify = method_mock
    cls_mock = MagicMock(return_value=instance_mock)

    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.classify(_VALID_IMAGE)
    assert exc_info.value.status_code == 504


async def test_extract_remote_error_returns_502(client: VisionClient) -> None:
    """Modal remote execution failure surfaces as 502."""
    aio_mock = AsyncMock(side_effect=RuntimeError("container crashed"))
    method_mock = MagicMock()
    method_mock.remote.aio = aio_mock
    instance_mock = MagicMock()
    instance_mock.extract = method_mock
    cls_mock = MagicMock(return_value=instance_mock)

    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.extract([_VALID_IMAGE])
    assert exc_info.value.status_code == 502


async def test_classify_remote_error_returns_502(client: VisionClient) -> None:
    """Modal remote execution failure on classify surfaces as 502."""
    aio_mock = AsyncMock(side_effect=RuntimeError("container crashed"))
    method_mock = MagicMock()
    method_mock.remote.aio = aio_mock
    instance_mock = MagicMock()
    instance_mock.classify = method_mock
    cls_mock = MagicMock(return_value=instance_mock)

    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.classify(_VALID_IMAGE)
    assert exc_info.value.status_code == 502


async def test_classify_non_dict_returns_safe_default(client: VisionClient) -> None:
    """Defensive fallback: non-dict Modal classify result → ambiguous default."""
    cls_mock = _make_modal_mock({})
    cls_mock.return_value.classify.remote.aio = AsyncMock(return_value="oops")
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.classify(_VALID_IMAGE)
    assert result == {"classification": "ambiguous", "confidence": 0.0}


async def test_extract_non_dict_returns_safe_default(client: VisionClient) -> None:
    """Defensive fallback: non-dict Modal extract result → empty books."""
    cls_mock = _make_modal_mock({})
    cls_mock.return_value.extract.remote.aio = AsyncMock(return_value="oops")
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.extract([_VALID_IMAGE])
    assert result == {"books": []}


def _make_method_mock(
    name: str,
    *,
    return_value: object = None,
    side_effect: BaseException | None = None,
) -> MagicMock:
    """Mock modal.Cls whose named method's .remote.aio() behaves as given."""
    aio_mock = AsyncMock(return_value=return_value, side_effect=side_effect)
    method_mock = MagicMock()
    method_mock.remote.aio = aio_mock
    instance_mock = MagicMock()
    setattr(instance_mock, name, method_mock)
    cls_mock = MagicMock(return_value=instance_mock)
    return cls_mock


async def test_compare_covers_returns_dict(client: VisionClient) -> None:
    cls_mock = _make_method_mock(
        "compare_covers", return_value={"same_book": False, "confidence": 0.8}
    )
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.compare_covers(_VALID_IMAGE, _VALID_IMAGE)
    assert result["same_book"] is False


async def test_compare_covers_non_dict_falls_back(client: VisionClient) -> None:
    cls_mock = _make_method_mock("compare_covers", return_value="garbage")
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.compare_covers(_VALID_IMAGE, _VALID_IMAGE)
    assert result == {"same_book": False, "confidence": 0.0}


async def test_compare_covers_timeout_returns_504(client: VisionClient) -> None:
    cls_mock = _make_method_mock("compare_covers", side_effect=TimeoutError())
    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.compare_covers(_VALID_IMAGE, _VALID_IMAGE)
    assert exc_info.value.status_code == 504


async def test_compare_covers_failure_returns_502(client: VisionClient) -> None:
    cls_mock = _make_method_mock("compare_covers", side_effect=RuntimeError("boom"))
    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.compare_covers(_VALID_IMAGE, _VALID_IMAGE)
    assert exc_info.value.status_code == 502


async def test_read_back_text_returns_dict(client: VisionClient) -> None:
    cls_mock = _make_method_mock(
        "read_back_text", return_value={"raw_text": "blurb", "isbn_text": "978"}
    )
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.read_back_text(_VALID_IMAGE)
    assert result["raw_text"] == "blurb"


async def test_read_back_text_non_dict_falls_back(client: VisionClient) -> None:
    cls_mock = _make_method_mock("read_back_text", return_value=None)
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.read_back_text(_VALID_IMAGE)
    assert result == {}


async def test_read_back_text_timeout_returns_504(client: VisionClient) -> None:
    cls_mock = _make_method_mock("read_back_text", side_effect=TimeoutError())
    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.read_back_text(_VALID_IMAGE)
    assert exc_info.value.status_code == 504


async def test_read_back_text_failure_returns_502(client: VisionClient) -> None:
    cls_mock = _make_method_mock("read_back_text", side_effect=RuntimeError("boom"))
    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.read_back_text(_VALID_IMAGE)
    assert exc_info.value.status_code == 502


async def test_analyze_returns_dict(client: VisionClient) -> None:
    cls_mock = _make_method_mock(
        "analyze", return_value={"classify": {"classification": "book"}, "extract": {"books": []}}
    )
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.analyze(_VALID_IMAGE, excluded_books=None)
    assert result["classify"] == {"classification": "book"}


async def test_analyze_non_dict_falls_back_to_ambiguous(client: VisionClient) -> None:
    cls_mock = _make_method_mock("analyze", return_value=[1, 2])
    with patch.object(client, "_modal_cls", cls_mock):
        result = await client.analyze(_VALID_IMAGE, excluded_books=None)
    assert result == {
        "classify": {"classification": "ambiguous", "confidence": 0.0},
        "extract": None,
    }


async def test_analyze_timeout_returns_504(client: VisionClient) -> None:
    cls_mock = _make_method_mock("analyze", side_effect=TimeoutError())
    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.analyze(_VALID_IMAGE, excluded_books=None)
    assert exc_info.value.status_code == 504


async def test_analyze_failure_returns_502(client: VisionClient) -> None:
    cls_mock = _make_method_mock("analyze", side_effect=RuntimeError("boom"))
    with (
        patch.object(client, "_modal_cls", cls_mock),
        pytest.raises(HTTPException) as exc_info,
    ):
        await client.analyze(_VALID_IMAGE, excluded_books=None)
    assert exc_info.value.status_code == 502
