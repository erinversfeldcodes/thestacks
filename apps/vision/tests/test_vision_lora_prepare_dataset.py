"""Unit tests for the vision title-extraction LoRA dataset builder (pure parts; no network)."""

import random
from pathlib import Path

from PIL import Image

from app.vision_lora.prepare_dataset import (
    _normalise_title,
    augment_single,
    composite_multi,
    eval_title_exclusions,
    render_reading_list,
)


def _img(w: int = 120, h: int = 180) -> Image.Image:
    return Image.new("RGB", (w, h), (200, 180, 160))


def test_normalise_title_strips_punct_and_case() -> None:
    assert _normalise_title("The Idiot!") == "the idiot"
    assert _normalise_title("Either/Or") == "either or"


def test_eval_exclusions_reads_expect_titles(tmp_path: Path) -> None:
    corpus = tmp_path / "corpus.exs"
    corpus.write_text('expect_title: "Flyboys"\n  expect_title: "Train to Crystal City"\n')
    excl = eval_title_exclusions(corpus)
    assert "flyboys" in excl
    assert "train to crystal city" in excl


def test_eval_exclusions_missing_file_is_empty(tmp_path: Path) -> None:
    assert eval_title_exclusions(tmp_path / "nope.exs") == set()


def test_augment_single_covers_weak_strata() -> None:
    variants = augment_single(_img())
    tags = [t for _, t in variants]
    assert tags.count("hostile_orientation") == 3
    assert "clear_cover" in tags
    assert "cutoff" in tags
    assert tags.count("illegible") == 2
    assert all(isinstance(im, Image.Image) and im.size[0] > 0 for im, _ in variants)


def test_composite_multi_labels_every_cover() -> None:
    covers: list[tuple[Image.Image, dict[str, object]]] = [
        (_img(), {"title": "A", "author": "x"}),
        (_img(), {"title": "B", "author": "y"}),
    ]
    image, books = composite_multi(covers)
    assert isinstance(image, Image.Image)
    assert [b["title"] for b in books] == ["A", "B"]


def test_render_reading_list_produces_an_image() -> None:
    books: list[dict[str, object]] = [
        {"title": "A", "author": "x"},
        {"title": "B", "author": None},
    ]
    im = render_reading_list(books, random.Random(1))
    assert isinstance(im, Image.Image)
    assert im.size[1] > 0
