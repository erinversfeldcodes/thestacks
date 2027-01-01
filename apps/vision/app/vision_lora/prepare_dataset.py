"""Build a labelled image->title training set for the vision title-extraction LoRA.

The 4B is strong on clean covers (22/22) and orientation (12/12) but weak on
multi-book, degraded, and cluttered images. The eval corpus (122 owner photos)
is the ONLY gate we have, so it is held out: this builder sources DIFFERENT books
from Open Library and augments them into the shapes of the weak strata, so the
adapter learns the hard cases without ever seeing an eval image or eval title.

Strategy (every example carries its ground-truth title/author as the label):
  * pull (cover, title, author) across diverse subjects from Open Library;
  * augment each cover into weak-strata variants (mirror/rotate -> orientation,
    crop -> cutoff, blur+darken -> illegible);
  * composite 2-3 covers side by side -> multi-book examples;
  * render reading-list text -> screenshot/clutter examples (the mixed_text case).

Output: `<out>/images/*.jpg` + `<out>/metadata.jsonl`, one object per line:
  {"image": "images/0001.jpg", "books": [{"title": ..., "author": ...}], "tag": "<stratum>"}

⚠️ POSITIVES ONLY. A synthetic-only, all-positive corpus regressed the eval by 5
points (it forgets the "not a book" class) and did not fix multi-book. Append real
hard examples AND negatives ({"books": []}) to the metadata.jsonl this writes —
see app/vision_lora/README.md "Samples needed".

NEVER commit the built dataset (images or metadata) — it is derived training data,
regenerated on demand, and kept out of the repo like the text-LoRA corpus.
"""

from __future__ import annotations

import argparse
import io
import json
import random
import re
import time
import urllib.parse
import urllib.request
from pathlib import Path

from PIL import Image, ImageDraw, ImageEnhance, ImageFilter, ImageFont, ImageOps

_UA = "TheStacks-vision-dataset-builder/0.1 (book-identification fine-tune)"
_OL_SEARCH = "https://openlibrary.org/search.json"
_OL_COVER = "https://covers.openlibrary.org/b/id/{cover_i}-L.jpg"
_REQ_PAUSE_S = 0.3  # polite to Open Library's identified-client rate

# Diverse subjects so the adapter sees breadth, not one genre's cover style.
_QUERIES = (
    "subject:fiction",
    "subject:history",
    "subject:science",
    "subject:children",
    "subject:poetry",
    "subject:cooking",
    "subject:philosophy",
    "subject:biography",
    "subject:fantasy",
    "subject:mystery",
    "subject:art",
    "subject:travel",
)


def _get(url: str) -> bytes:
    # Catalogue-provided https URLs only (OL/GB cover + API endpoints); refusing
    # anything else means the dynamic-scheme (file://) risk the semgrep rule
    # flags cannot arise.
    if not url.startswith("https://"):
        raise ValueError(f"refusing non-https URL: {url[:40]!r}")
    req = urllib.request.Request(url, headers={"User-Agent": _UA})
    with urllib.request.urlopen(req, timeout=30) as r:  # nosemgrep
        return bytes(r.read())


def _normalise_title(title: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", title.lower()).strip()


def eval_title_exclusions(corpus_path: Path) -> set[str]:
    """Normalised titles from the held-out eval corpus, to exclude from training.

    Training on an OL cover of an eval book's title would let the model answer
    from memory instead of reading — contaminating the only gate we have. The
    corpus is Elixir; we only need its `expect_title:` string literals.
    """
    if not corpus_path.exists():
        return set()
    text = corpus_path.read_text(encoding="utf-8")
    return {_normalise_title(m) for m in re.findall(r'expect_title:\s*"([^"]+)"', text)}


def fetch_books(
    count: int, exclude_titles: set[str], rng: random.Random
) -> list[dict[str, object]]:
    """Fetch up to `count` {title, author, cover_i} works across diverse subjects,
    skipping any whose title matches a held-out eval title."""
    out: list[dict[str, object]] = []
    seen_covers: set[int] = set()
    page = 1
    queries = list(_QUERIES)
    rng.shuffle(queries)
    while len(out) < count:
        progressed = False
        for q in queries:
            if len(out) >= count:
                break
            params = urllib.parse.urlencode(
                {"q": q, "fields": "title,author_name,cover_i", "limit": 50, "page": page}
            )
            try:
                docs = json.loads(_get(f"{_OL_SEARCH}?{params}")).get("docs", [])
            except Exception:
                continue
            time.sleep(_REQ_PAUSE_S)
            for d in docs:
                title = d.get("title")
                cover_i = d.get("cover_i")
                authors = d.get("author_name") or []
                if not title or not cover_i or cover_i in seen_covers:
                    continue
                if _normalise_title(title) in exclude_titles:
                    continue
                seen_covers.add(cover_i)
                out.append(
                    {"title": title, "author": authors[0] if authors else None, "cover_i": cover_i}
                )
                progressed = True
                if len(out) >= count:
                    break
        if not progressed:
            break
        page += 1
    return out


def download_cover(cover_i: int) -> Image.Image | None:
    try:
        raw = _get(_OL_COVER.format(cover_i=cover_i))
        im = Image.open(io.BytesIO(raw)).convert("RGB")
    except Exception:
        return None
    time.sleep(_REQ_PAUSE_S)
    # OL returns a 1x1 placeholder when a cover is missing despite a cover_i.
    if im.size[0] < 50 or im.size[1] < 50:
        return None
    return im


def _font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    try:
        return ImageFont.load_default(size=size)
    except TypeError:  # Pillow < 10 has no size arg
        return ImageFont.load_default()


def augment_single(im: Image.Image) -> list[tuple[Image.Image, str]]:
    """Weak-strata variants of one cover, each tagged with the stratum it targets."""
    variants: list[tuple[Image.Image, str]] = [(im, "clear_cover")]
    variants.append((ImageOps.mirror(im), "hostile_orientation"))
    variants.append((im.rotate(180), "hostile_orientation"))
    variants.append((im.rotate(90, expand=True), "hostile_orientation"))
    w, h = im.size
    variants.append((im.crop((0, 0, w, int(h * 0.6))), "cutoff"))  # top kept, bottom cut
    variants.append((im.filter(ImageFilter.GaussianBlur(radius=2.2)), "illegible"))
    variants.append((ImageEnhance.Brightness(im).enhance(0.35), "illegible"))
    return variants


def composite_multi(
    covers: list[tuple[Image.Image, dict[str, object]]],
) -> tuple[Image.Image, list[dict[str, object]]]:
    """Paste 2-3 covers side by side -> one multi-book example + its label list."""
    target_h = 500
    scaled = []
    for im, _ in covers:
        ratio = target_h / im.size[1]
        scaled.append(im.resize((max(1, int(im.size[0] * ratio)), target_h)))
    gap = 24
    total_w = sum(s.size[0] for s in scaled) + gap * (len(scaled) + 1)
    canvas = Image.new("RGB", (total_w, target_h + gap * 2), (245, 243, 238))
    x = gap
    for s in scaled:
        canvas.paste(s, (x, gap))
        x += s.size[0] + gap
    books = [{"title": meta["title"], "author": meta["author"]} for _, meta in covers]
    return canvas, books


def render_reading_list(books: list[dict[str, object]], rng: random.Random) -> Image.Image:
    """Render a 'reading list' screenshot of 'Title — Author' lines (mixed_text)."""
    width = 720
    line_h = 54
    pad = 40
    height = pad * 2 + line_h * len(books)
    canvas = Image.new("RGB", (width, height), (252, 251, 248))
    draw = ImageDraw.Draw(canvas)
    title_font = _font(26)
    author_font = _font(20)
    y = pad
    for b in books:
        draw.text((pad, y), str(b["title"]), fill=(28, 24, 20), font=title_font)
        if b["author"]:
            draw.text((pad, y + 26), f"by {b['author']}", fill=(110, 100, 86), font=author_font)
        y += line_h
    return canvas


def build_dataset(out_dir: Path, n_books: int, seed: int, corpus_path: Path) -> dict[str, int]:
    """Build the full augmented dataset; returns a per-tag count summary."""
    rng = random.Random(seed)
    exclusions = eval_title_exclusions(corpus_path)
    images_dir = out_dir / "images"
    images_dir.mkdir(parents=True, exist_ok=True)
    meta_path = out_dir / "metadata.jsonl"

    books = fetch_books(n_books, exclusions, rng)
    downloaded: list[tuple[Image.Image, dict[str, object]]] = []
    for b in books:
        im = download_cover(int(str(b["cover_i"])))
        if im is not None:
            downloaded.append((im, b))

    counts: dict[str, int] = {}
    idx = 0
    with meta_path.open("w", encoding="utf-8") as fh:

        def _write(image: Image.Image, label_books: list[dict[str, object]], tag: str) -> None:
            nonlocal idx
            idx += 1
            rel = f"images/{idx:05d}.jpg"
            image.convert("RGB").save(out_dir / rel, "JPEG", quality=90)
            fh.write(json.dumps({"image": rel, "books": label_books, "tag": tag}) + "\n")
            counts[tag] = counts.get(tag, 0) + 1

        for im, meta in downloaded:
            label = [{"title": meta["title"], "author": meta["author"]}]
            for variant, tag in augment_single(im):
                _write(variant, label, tag)

        # Multi-book composites + reading-list screenshots from random groups.
        pool = downloaded[:]
        rng.shuffle(pool)
        while len(pool) >= 2:
            group = [pool.pop() for _ in range(min(rng.choice([2, 3]), len(pool)))]
            composite, label_books = composite_multi(group)
            _write(composite, label_books, "multiple_books")
            _write(render_reading_list(label_books, rng), label_books, "mixed_text")

    return counts


def main() -> None:
    ap = argparse.ArgumentParser(description="Build the vision title-extraction LoRA dataset.")
    ap.add_argument("--out", type=Path, required=True, help="output directory (never commit it)")
    ap.add_argument("--n-books", type=int, default=400, help="distinct OL books to fetch")
    ap.add_argument("--seed", type=int, default=20261218)
    ap.add_argument(
        "--eval-corpus",
        type=Path,
        default=Path(__file__).resolve().parents[4] / "apps/core/priv/eval/vision_corpus.exs",
        help="held-out eval corpus; its titles are excluded from training",
    )
    args = ap.parse_args()
    counts = build_dataset(args.out, args.n_books, args.seed, args.eval_corpus)
    total = sum(counts.values())
    print(f"wrote {total} examples to {args.out}")
    for tag in sorted(counts):
        print(f"  {tag:20} {counts[tag]}")


if __name__ == "__main__":
    main()
