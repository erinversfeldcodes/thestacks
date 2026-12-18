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
- **Anti-forgetting:** low rank, few epochs, and the `clear_cover` examples ride
  in the same corpus, so the adapter cannot trade 22/22 clean for the weak tail.
- **The ship gate is the existing `mix eval.vision`,** not a second metric that
  could drift from it. Promotion is deliberate and eval-gated, never automatic;
  RAG/grounding + the 4B base stay the default if the adapter does not clear it.
- **Never commit** the dataset, the images, or the adapter — all derived,
  regenerated on demand, and kept out of the repo.
