# Shared craft LoRA — training ONE platform voice adapter, safely

This is the tooling to fine-tune a single small LoRA adapter on the platform's
**craft corpus** (the VOICE layer) and prove it is safe before anything uses it.
ONE shared adapter is trained once and served to **every** user; per-user
adapters are deferred for cost (ADR 027 §6a). Knowledge stays in the separate RAG
arms — a LoRA is never knowledge's job. **RAG-only is the default and always
available**; the shared LoRA is an optional enhancement that ships *only* if it
clears the privacy ship-gate. You run the training; the gate decides.

The corpus splits two ways under `--corpus-dir`:

- **`public/`** — public-domain / shareable craft sources that train the voice.
  These sit in the base model's pretraining set, so their membership is **not** a
  privacy harm and they never enter the membership-inference veto.
- **`private/`** — the owner's own unpublished writing (optional; empty in the
  near-term public-only setup). The membership-inference veto is scoped to
  **these** documents only, because a shared adapter serves everyone, so any
  private content it trained on could leak to anyone.

> ⚠️ A LoRA memorises. The research behind the gate saw a canary repeated 16
> times reproduced *in full* on a 7B LoRA, and membership-inference at ~0.9 AUC —
> a small corpus over a few epochs crosses the memorisation threshold for every
> document. That is why the gate is a hard precondition, not a nicety.

## The pipeline

```
corpus/public/*.txt,*.md  (+ optional corpus/private/*)
   │
   ▼  prepare_corpus.prepare()         near-dup DEDUP + paragraph packing
   │                                   + planted CANARIES (16×, the threshold)
   ▼  modal_app.train()                PEFT LoRA: LOW rank, FEW epochs, DROPOUT
   │                                   → the ONE shared adapter saved under the
   │                                     fixed SHARED id
   ▼  modal_app.evaluate()             the ship-gate, three independent vetoes:
   │                                     • canary   — did it recite a planted marker?
   │                                     • extraction — did it reproduce a long run
   │                                                    of a training document?
   │                                     • MIA      — PRIVATE-scoped, BASE-CONTROLLED:
   │                                                  can trained private docs be told
   │                                                  from held-out ones by the LoRA's
   │                                                  loss DELTA over the base? (empty
   │                                                  private set ⇒ passes trivially)
   ▼  privacy_eval.ship_decision()     SHIP only if every veto is clear
   │
   ▼  promote()                        writes the SHIPPED marker iff cleared
                                       (removes it otherwise); the dialogue
                                       server loads the shared adapter for ALL
                                       users ONLY when that marker is present —
                                       the gate's teeth
```

The three pieces split by testability:

| File | What | Tested |
|------|------|--------|
| `prepare_corpus.py` | dedup + packing + canary planting | ✅ unit (`tests/test_lora_prepare_corpus.py`) |
| `privacy_eval.py` | the ship-gate metrics + `ship_decision` | ✅ unit (`tests/test_lora_privacy_eval.py`) |
| `promote.py` | writes/removes the SHIPPED marker from the verdict | ✅ unit (`tests/test_lora_promote.py`) |
| `modal_app.py` | the Modal GPU train + eval + promote harness | ▶ you run it on Modal |

## Run it

From `apps/vision/`, with Modal configured (`modal token new` once) and
`HF_TOKEN` exported (the base checkpoint is HF-gated):

```sh
modal run app/lora/modal_app.py --corpus-dir ./path/to/corpus
# corpus/public/*.txt,*.md  → trains the voice (required)
# corpus/private/*.txt,*.md → owner's own writing, MIA-scoped (optional)
# per-run knobs: --epochs, --rank, --dropout, --learning-rate — lower rank / higher dropout = less memorisation (to clear the ship-gate).
# --holdout N → how many PRIVATE docs to reserve as MIA non-members (default 2).
# long run? use `modal run --detach …` so a closed terminal can't kill it.
```

It reads `public/` and `private/` `.txt`/`.md` files, holds **`holdout` private
documents out** (never trained on, so the membership-inference test has true
non-members), prepares and trains the one shared adapter on the rest, then runs
the ship-gate and prints a verdict:

```json
{ "ship": false, "reasons": ["canary leak rate 0.125 exceeds 0.0"], ... }
```

- `ship: true` → the gate cleared it; the run writes the `SHIPPED` marker beside
  the adapter and the dialogue server will load it. RAG-only stays available as
  the fallback.
- `ship: false` → the run removes any `SHIPPED` marker, so the adapter is **not
  served**; the reasons name which veto fired. RAG-only remains the default.

Richer formats (PDF/ePub/DOCX) go through the vision document extractor first, or
export them to text; the pipeline takes text in.

## Knobs (all have safe defaults)

| Where | Knob | Default | Note |
|-------|------|---------|------|
| `train()` | `base_model` | `meta-llama/Llama-3.1-8B-Instruct` | your chosen base |
| `train()` | `rank` / `epochs` / `dropout` | `16` / `1` / `0.1` | anti-memorisation mitigations; `--rank`/`--epochs` are CLI flags — keep them low |
| `main()` | `holdout` | `2` | PRIVATE documents reserved as MIA non-members |
| `prepare()` | `canary_count` / `canary_repeats` | `8` / `16` | 16× is the threshold the gate must prove safe |
| `ShipThresholds` | canary `0.0`, extraction `50`, MIA `0.60` | — | the ship bar; tighten, don't loosen |

The MIA veto is **private-scoped** and **base-controlled**: it keys on the LoRA's
loss *delta over the base model* on PRIVATE documents only, so public-domain
sources the base already saw cannot confound it. A public-only corpus leaves the
MIA set empty and it passes trivially — correct, as there is no private
membership to leak. The threshold stays strict; the fix is the scope + base
control, not a looser number.

Versions, GPU type and corpus size are account-specific — adjust in `modal_app.py`.

## Handling — this is sensitive

The shared adapter is PLATFORM content (the owner's craft voice), not per-user
PII — it is the same for everyone. But any `private/` text that trains it is the
most sensitive text the platform holds, and the adapter is a derived copy of it.
So:

- The training sequences live only **in memory** during the Modal run; only the
  adapter weights are written, under the fixed SHARED id on the shared volume.
- A shared adapter trained on private content serves everyone, so putting
  anything under `private/` is a deliberate, gate-measured choice — the MIA veto
  is what proves it did not memorise. The near-term setup is **public-only**.
- Never commit an adapter, a prepared corpus, or an eval log to the repo.
