# Vision title-extraction LoRA — fine-tuning the 4B on the weak strata

The Qwen3-VL-4B vision model reads clean covers almost perfectly (eval
`clear_cover` 22/22, `hostile_orientation` 12/12) but is weak on the hard tail:
multi-book images (0/1), degraded/illegible (1/10), stylised typography (2/4),
books-in-a-scene (5/12). The cheap levers were measured and found not to move
this: **max_pixels is dead** (2 MP = baseline, confirmed by a 224px control —
the model is not resolution-starved), **grounding is already built**
(`Stacks.Books.CandidateScorer` re-ranks OL/GB candidates), and a **bigger model
barely helps** (7B is only +2 overall and *also* 0/1 on multi-book). A LoRA
trained on the hard cases is the remaining lever.

> 🔴 **RESULT — first attempt (synthetic-only corpus): 79/122, a 5-point
> REGRESSION.** An all-positive corpus of OL covers + augmentation taught the
> model to call everything a book: `negative` 20→18 and `book_adjacent` 5→2 are
> the *entire* −5, while `multiple_books` stayed 0/1 — the synthetic side-by-side
> composites never taught the real target. Two load-bearing lessons for the
> corpus: **(1) negatives are mandatory** (an all-positive corpus forgets the
> "not a book" class), and **(2) real hard examples are required** — augmented
> clean covers are not the real degraded / multi-book distribution. See
> **Samples needed** before adding data.

> ⚠️ This is a SEPARATE, from-scratch pipeline. `app/lora/` is the **writing
> assistant's** text voice adapter (Llama-3.1-8B) — unrelated to vision.

## The pipeline

```
prepare_dataset.py   OL covers (title+author ground truth) + weak-strata
   │                 augmentation (mirror/rotate → orientation, crop → cutoff,
   │                 blur+darken → illegible, multi-cover composites → multi-book,
   │                 rendered reading-lists → mixed_text). EVAL TITLES EXCLUDED.
   ▼
modal_app.train()    Qwen3-VL + AutoProcessor; the VISION TOWER IS FROZEN; a LoRA
   │                 rides the LM projections only. Train on the assistant answer
   │                 (prompt masked). Saves ONE adapter to the shared volume.
   ▼
serve (Phase D)      load the adapter in VisionModel behind a flag, deploy to a
   │                 throwaway MODAL_APP_NAME.
   ▼
mix eval.vision      THE SHIP GATE — the existing eval, not a metric in here. Run
                     it against the adapter variant; SHIP only if it beats 84/122
                     with NO stratum regressing (protect clear_cover 22/22).
```

## Samples needed (read before adding real examples)

The synthetic builder gives VOLUME and the easy transforms; it does NOT give what
the model is actually weak at. The regression above is the proof — real, labelled
hard examples, and **negatives above all**, are what the corpus needs.

Each example is one line in `metadata.jsonl` beside its image under `images/`:

```json
{"image": "images/real_0001.jpg", "books": [{"title": "The Idiot", "author": "Elif Batuman"}], "tag": "book_adjacent"}
{"image": "images/real_0002.jpg", "books": [], "tag": "negative"}
```

The trainer already handles `books: []` (it trains the model to answer
`{"books": []}`), so negatives need **no code** — just the entries.

Priority order for real examples (most valuable first):

1. **Negatives — REQUIRED.** Real non-book photos — objects, scenes, non-book
   screenshots, and book-LOOKALIKES (DVD spines, board-game boxes, notebooks) —
   labelled `books: []`. The −5 regression was entirely the missing negative
   class. Aim for negatives ≈ **15–20% of the whole corpus** (mirrors the eval's
   20/122). A few dozen negatives against ~3 000 synthetic positives is still
   effectively all-positive and will regress again.
2. **Real multi-book photos** — the actual target the synthetic composites failed
   (`multiple_books` stayed 0/1): several real books in one frame, each labelled.
3. **Real degraded / illegible** (blur, glare, dark) and **stylised typography**
   covers — the weak strata augmentation only approximates.
4. A few **clean covers / reversed shots** as anchors (the model is already strong
   here; a handful keeps it from drifting).

**Balance matters more than volume.** Mirror the eval's strata proportions, and
don't let the synthetic positives swamp the real data — either cap the synthetic
side (`--n-books` low, e.g. 60–100 → ~500–900 examples) or add real examples in
the hundreds. Build the synthetic base first, then append the real lines to the
same `metadata.jsonl` and drop the images in `images/`.

⛔ **Never** use an eval image or an eval title (`apps/core/priv/eval/vision_corpus.exs`)
as a training example — it is the only gate, and training on it fakes a pass. The
builder enforces this for OL titles; keep it in mind for hand-added real photos.

## Run it

```sh
# 1) build the dataset (never committed — derived training data):
cd apps/vision
.venv/bin/python3 -m app.vision_lora.prepare_dataset --out ./ds --n-books 400

# 2) train on Modal GPU (MODAL_TOKEN_* in the env; the base model is ungated):
.venv/bin/python3 -m modal run app/vision_lora/modal_app.py --dataset-dir ./ds
#    per-run knobs: --rank, --epochs; GPU via VISION_LORA_GPU (default A10G).

# 3) deploy the adapter variant + score it (Phase D):
#    VISION_LORA_ADAPTER=<adapter dir> MODAL_APP_NAME=thestacks-vision-exp-lora \
#      .venv/bin/python3 -m modal deploy modal_app.py
#    VISION_SERVICE_URL=<variant url> mix eval.vision   # never --record a variant
```

## Load-bearing decisions

- **Eval titles are excluded from training.** The 122-image eval corpus is the
  only gate; training on an OL cover of an eval title would let the model answer
  from memory instead of reading. `prepare_dataset.eval_title_exclusions` enforces
  it against `apps/core/priv/eval/vision_corpus.exs`.
- **The vision tower is frozen.** Only the language model gets a LoRA — this
  preserves the strong cover reading we must not lose, and cuts both GPU memory
  and catastrophic-forgetting risk.
- **Anti-forgetting:** low rank, few epochs, the `clear_cover` examples ride in
  the same corpus, AND a healthy proportion of NEGATIVE (non-book) examples.
  Without negatives the adapter forgets the "not a book" class — that was the
  entire measured −5 regression (see **RESULT** above). Negatives are not
  optional; they are the anti-forgetting mechanism that matters most here.
- **The ship gate is the existing `mix eval.vision`,** not a second metric that
  could drift from it. Promotion is deliberate and eval-gated, never automatic;
  RAG/grounding + the 4B base stay the default if the adapter does not clear it.
- **Never commit** the dataset, the images, or the adapter — all derived,
  regenerated on demand, and kept out of the repo.
