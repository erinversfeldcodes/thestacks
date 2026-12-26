"""Local barcode-based ISBN scanner: the fast, cheap CPU pre-pass that
short-circuits the VLM when a barcode is present.

The fast path is one pyzbar decode on the as-uploaded image, then a sweep of
cheap orientation variants (mirror, rotations — pyzbar can't decode mirrored
barcodes, which screenshot-of-screenshot uploads produce). When
``VISION_BARCODE_ROBUST`` is set, a ROBUST path runs ONLY AFTER the fast path
fails: a stronger decoder (zxing-cpp) on each orientation, then enhanced copies
(2x upscale + sharpen, grayscale + autocontrast) through both decoders — for the
angled / blurry / low-contrast barcodes pyzbar misses (the hostile_barcode
stratum). The fast path is byte-for-byte unchanged, so a clean barcode decodes
exactly as before and cannot regress.

Safety contract: ``local_isbn_scan`` never raises — any failure returns None and
the VLM path proceeds. Every candidate string is check-digit-validated by
``_extract_isbn`` before it is trusted, so a stray decode cannot inject a
well-formed-looking but invalid ISBN.
"""

from __future__ import annotations

import io
import logging
import os
from typing import Any

logger = logging.getLogger(__name__)

# Read once at import; baked into the front-door container by modal_app's
# `_ENV_OVERRIDES` when set. Off = the measured pyzbar-only baseline, and the
# zxing-cpp wheel is not even installed (modal_app gates the dep on the same
# flag), so `_scan_zxing` no-ops.
_ROBUST = bool(os.environ.get("VISION_BARCODE_ROBUST"))


def _is_valid_isbn13(digits: str) -> bool:
    """Check whether *digits* is a valid ISBN-13 (EAN-13 with 978/979 prefix)."""
    if len(digits) != 13 or not digits.isdigit():
        return False
    if not digits.startswith(("978", "979")):
        return False
    total = sum(int(d) * (1 if i % 2 == 0 else 3) for i, d in enumerate(digits))
    return total % 10 == 0


def _is_valid_isbn10(text: str) -> bool:
    """Check whether *text* is a valid ISBN-10."""
    if len(text) != 10:
        return False
    if not text[:9].isdigit():
        return False
    last = text[9]
    if last not in "0123456789Xx":
        return False
    total = sum(int(d) * (10 - i) for i, d in enumerate(text[:9]))
    total += 10 if last in "Xx" else int(last)
    return total % 11 == 0


def _extract_isbn(data: str) -> str | None:
    """Return *data* if it is a valid ISBN-10 or ISBN-13, else ``None``."""
    cleaned = data.strip()
    if _is_valid_isbn13(cleaned):
        return cleaned
    if _is_valid_isbn10(cleaned):
        return cleaned
    return None


def _scan_pyzbar(image: Any) -> str | None:
    """Decode with pyzbar; the first check-digit-valid ISBN wins, else None."""
    from pyzbar.pyzbar import decode

    for barcode in decode(image):
        isbn = _extract_isbn(barcode.data.decode("utf-8", errors="replace"))
        if isbn is not None:
            return isbn
    return None


def _scan_zxing(image: Any) -> str | None:
    """Decode with zxing-cpp — markedly more robust on angled / damaged /
    low-contrast codes than pyzbar. Returns None when the package is absent (the
    robust path is gated on the same flag that installs it) or nothing valid is
    found. Never raises."""
    try:
        import zxingcpp
    except Exception:
        return None
    try:
        for result in zxingcpp.read_barcodes(image):
            isbn = _extract_isbn(result.text)
            if isbn is not None:
                return isbn
    except Exception:
        return None
    return None


def _orientations(image: Any) -> list[Any]:
    """The as-uploaded image FIRST, then the cheap orientation variants. Order
    matters: the first element preserves the fast path's original behaviour.
    pyzbar (and zxing) are orientation-sensitive, and mirrored codes come from
    screenshot-of-screenshot uploads."""
    from PIL import Image

    mirrored = image.transpose(Image.Transpose.FLIP_LEFT_RIGHT)
    return [
        image,
        mirrored,
        image.transpose(Image.Transpose.ROTATE_90),
        image.transpose(Image.Transpose.ROTATE_180),
        image.transpose(Image.Transpose.ROTATE_270),
        mirrored.transpose(Image.Transpose.ROTATE_90),
    ]


def _enhance_variants(image: Any) -> list[Any]:
    """Enhanced copies that rescue a soft / small / low-contrast barcode a plain
    decode misses: a 2x LANCZOS upscale, sharpened; and a grayscale autocontrast
    pass. Cheap PIL-only transforms — no OpenCV."""
    from PIL import Image, ImageEnhance, ImageOps

    width, height = image.size
    upscaled = image.resize((width * 2, height * 2), Image.Resampling.LANCZOS)
    return [
        ImageEnhance.Sharpness(upscaled).enhance(2.0),
        ImageOps.autocontrast(image.convert("L")),
    ]


def local_isbn_scan(image_bytes: bytes) -> str | None:
    """Attempt to decode an ISBN barcode from raw image bytes.

    Fast path (always): pyzbar on the as-uploaded image, then on its orientation
    variants. Robust path (``VISION_BARCODE_ROBUST``, only AFTER the fast path
    fails): zxing-cpp on each orientation, then both decoders on enhanced copies.

    Returns the ISBN string on success, ``None`` otherwise. Never raises.
    """
    try:
        from PIL import Image

        original = Image.open(io.BytesIO(image_bytes))
        original.load()

        orientations = _orientations(original)

        # Fast path — UNCHANGED: pyzbar, as-uploaded image first. A clean barcode
        # decodes here, exactly as before the robust path existed.
        for image in orientations:
            isbn = _scan_pyzbar(image)
            if isbn is not None:
                return isbn

        if not _ROBUST:
            return None

        # Robust path — a stronger decoder on the same orientations, ...
        for image in orientations:
            isbn = _scan_zxing(image)
            if isbn is not None:
                logger.debug("local_isbn_scan: zxing recovered an orientation miss")
                return isbn

        # ... then both decoders on enhanced copies of the original.
        for enhanced in _enhance_variants(original):
            isbn = _scan_pyzbar(enhanced) or _scan_zxing(enhanced)
            if isbn is not None:
                logger.debug("local_isbn_scan: image enhancement recovered a miss")
                return isbn
    except Exception:
        logger.debug("local_isbn_scan failed silently", exc_info=True)
    return None
