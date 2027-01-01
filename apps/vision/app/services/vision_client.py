import asyncio
import os

import modal
from fastapi import HTTPException

from app.config import settings

_DEFAULT_APP_NAME = "thestacks-vision"


class VisionClient:
    """Calls the Modal-hosted Qwen2.5-VL model for classification and
    extraction. Credentials: MODAL_TOKEN_ID/SECRET env vars. The target app
    name comes from MODAL_APP_NAME (injected at deploy), so preview
    deployments call their own GPU class, not production's. One method per
    Modal-side VisionModel method (``classify``, ``extract``); the
    ``/analyze`` endpoint orchestrates the two-call flow.
    """

    def __init__(self) -> None:
        app_name = os.environ.get("MODAL_APP_NAME", _DEFAULT_APP_NAME)
        self._modal_cls = modal.Cls.from_name(app_name, "VisionModel")

    async def extract(
        self,
        images: list[str],
        excluded_books: list[str] | None = None,
    ) -> dict[str, object]:
        """Run the extract Modal method.

        ``excluded_books`` forwards the rejection-retry list ("Title by Author"
        strings the user has already rejected on a prior identification of
        this image) through to ``VisionModel.extract``, which appends a
        constraint clause to the extract prompt. ``None`` or an empty list
        leaves the baseline prompt unchanged.
        """
        try:
            model = self._modal_cls()
            result = await asyncio.wait_for(
                model.extract.remote.aio(images, excluded_books or []),
                timeout=float(settings.request_timeout_seconds),
            )
        except TimeoutError as exc:
            raise HTTPException(status_code=504, detail="Vision model request timed out") from exc
        except Exception as exc:
            raise HTTPException(
                status_code=502, detail=f"Vision model request failed: {exc}"
            ) from exc
        return result if isinstance(result, dict) else {"books": []}

    async def analyze(
        self,
        image: str,
        excluded_books: list[str] | None = None,
    ) -> dict[str, object]:
        """One dispatch: classify + conditional extract on a single GPU
        container (R0). Returns ``{"classify": {...}, "extract": {...} | None}``
        — the front door re-parses the classification authoritatively and uses
        ``extract`` only for a book.
        """
        try:
            model = self._modal_cls()
            result = await asyncio.wait_for(
                model.analyze.remote.aio(image, excluded_books or []),
                timeout=float(settings.request_timeout_seconds),
            )
        except TimeoutError as exc:
            raise HTTPException(status_code=504, detail="Vision model request timed out") from exc
        except Exception as exc:
            raise HTTPException(
                status_code=502, detail=f"Vision model request failed: {exc}"
            ) from exc
        if not isinstance(result, dict):
            return {"classify": {"classification": "ambiguous", "confidence": 0.0}, "extract": None}
        return result

    async def compare_covers(self, photo: str, cover: str) -> dict[str, object]:
        """Ask the VLM whether the uploaded photo and a candidate cover show the
        same book — the cover-corroboration seam (reuses the existing model)."""
        try:
            model = self._modal_cls()
            result = await asyncio.wait_for(
                model.compare_covers.remote.aio(photo, cover),
                timeout=float(settings.request_timeout_seconds),
            )
        except TimeoutError as exc:
            raise HTTPException(status_code=504, detail="Vision model request timed out") from exc
        except Exception as exc:
            raise HTTPException(
                status_code=502, detail=f"Vision model request failed: {exc}"
            ) from exc
        return result if isinstance(result, dict) else {"same_book": False, "confidence": 0.0}

    async def read_back_text(self, image: str) -> dict[str, object]:
        """Transcribe the visible text + printed ISBN line of a photo whose
        extract came back empty (the back-cover rescue). Same model, separate
        dispatch; the reply is a transcription claim, not an identification."""
        try:
            model = self._modal_cls()
            result = await asyncio.wait_for(
                model.read_back_text.remote.aio(image),
                timeout=float(settings.request_timeout_seconds),
            )
        except TimeoutError as exc:
            raise HTTPException(status_code=504, detail="Vision model request timed out") from exc
        except Exception as exc:
            raise HTTPException(
                status_code=502, detail=f"Vision model request failed: {exc}"
            ) from exc
        return result if isinstance(result, dict) else {}

    async def classify(self, image: str) -> dict[str, object]:
        try:
            model = self._modal_cls()
            result = await asyncio.wait_for(
                model.classify.remote.aio(image),
                timeout=float(settings.request_timeout_seconds),
            )
        except TimeoutError as exc:
            raise HTTPException(status_code=504, detail="Vision model request timed out") from exc
        except Exception as exc:
            raise HTTPException(
                status_code=502, detail=f"Vision model request failed: {exc}"
            ) from exc
        return (
            result
            if isinstance(result, dict)
            else {"classification": "ambiguous", "confidence": 0.0}
        )

    async def close(self) -> None:
        pass  # Modal client manages its own connection lifecycle
