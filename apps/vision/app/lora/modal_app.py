"""Modal app for the SHARED platform LoRA: train ONE adapter on the platform's
craft corpus, then run the privacy ship-gate against it.

This is the VOICE layer (knowledge stays in the separate RAG arms). A single
shared adapter is trained once and served to EVERY user; per-user adapters are
deferred for cost. RUN BY THE OWNER on Modal GPU. RAG-only is the default; the
adapter ships ONLY if the eval clears `ship_decision`:

    modal run app/lora/modal_app.py --corpus-dir ./corpus

`--corpus-dir` holds two subdirectories:
  * `public/`  -- public-domain / shareable sources that train the voice. In the
    base model's pretraining set, so their membership is NOT a privacy harm.
  * `private/` -- the owner's own unpublished writing (optional; empty in the
    near-term public-only setup). The membership-inference veto is scoped to
    THESE documents only.

Training text lives only in memory during the Modal run; ONLY the adapter
weights are saved, under the fixed SHARED id on the shared volume. Because the
shared adapter serves everyone, any PRIVATE content it trained on could leak to
anyone -- so the MIA veto below is scoped to `private/` and base-controlled, and
the held-out private split it needs is carved off here so those documents are
never trained on.

⚠️ Versions, GPU type and hyper-parameters are starting points — adjust to what
runs on your Modal account and corpus size. The mitigations (LOW rank, FEW
epochs, DROPOUT, and the near-dup dedup already done in prepare_corpus) are the
load-bearing part; keep them.
"""

# mypy: disable-error-code="untyped-decorator"
from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import modal

from app.lora.prepare_corpus import prepare
from app.lora.privacy_eval import (
    base_controlled_mia_auc,
    canary_leak_rate,
    extraction_overlap,
    ship_decision,
)
from app.lora.promote import (
    SCOPES,
    apply_ship_marker,
    scoped_shared_dir,
    snapshot_previous,
)

BASE_MODEL = "meta-llama/Llama-3.1-8B-Instruct"
ADAPTER_ROOT = "/adapters"

# The ONE shared platform adapter, served to every user. A fixed id (not a
# user's) on the shared volume: the serve path and `promote` below agree on it.
SHARED_ADAPTER_ID = "shared"

# Default artifact scope when none is passed. The shared volume is one volume
# across preview and prod, so the adapter lives under a per-scope subtree
# (`scoped_shared_dir`): a preview train/promote writes ONLY `/adapters/preview`,
# a prod one ONLY `/adapters/prod`. This is the writer half of the env-isolation
# the dialogue server reads — neither can touch the other's blessed adapter.
DEFAULT_SCOPE = "prod"

app = modal.App("stacks-lora")

image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install(
        "torch==2.5.1",
        "transformers==4.46.3",
        "peft==0.13.2",
        "datasets==3.1.0",
        "accelerate==1.1.1",
    )
    # Mount this repo's `app` package into the container so the module-level
    # `from app.lora...` imports below resolve on Modal (run `modal run` from
    # apps/vision, where `app` is importable).
    .add_local_python_source("app")
)

adapters = modal.Volume.from_name("stacks-lora-adapters", create_if_missing=True)

# The base model is HF-gated, so the GPU functions that fetch it need a read
# token, injected from the environment at run time (never committed) — the same
# model-loading secret the dialogue server uses.
_hf_secret = modal.Secret.from_dict({"HF_TOKEN": os.environ.get("HF_TOKEN", "")})


@app.function(
    image=image,
    gpu="A100-40GB",
    volumes={ADAPTER_ROOT: adapters},
    secrets=[_hf_secret],
    timeout=60 * 60 * 6,  # up to 6h: large corpora train well past the old 60m cap
)
def train(
    sequences: list[str],
    base_model: str = BASE_MODEL,
    rank: int = 16,
    epochs: int = 1,
    dropout: float = 0.1,
    learning_rate: float = 2e-4,
    scope: str = DEFAULT_SCOPE,
) -> str:
    """Train the ONE shared platform LoRA adapter on the prepared sequences and
    save it to the shared volume under the fixed SHARED id (not a user's), in the
    requested env `scope`'s subtree. The anti-memorisation mitigations are LOW
    rank, FEW epochs and DROPOUT here (near-dup dedup already applied upstream)."""
    import torch
    from datasets import Dataset
    from peft import LoraConfig, get_peft_model
    from transformers import (
        AutoModelForCausalLM,
        AutoTokenizer,
        DataCollatorForLanguageModeling,
        Trainer,
        TrainingArguments,
    )

    tokenizer = AutoTokenizer.from_pretrained(base_model)
    if tokenizer.pad_token is None:
        tokenizer.pad_token = tokenizer.eos_token
    model = AutoModelForCausalLM.from_pretrained(
        base_model, torch_dtype=torch.bfloat16, device_map="auto"
    )

    lora = LoraConfig(
        r=rank,
        lora_alpha=rank * 2,
        lora_dropout=dropout,
        target_modules=["q_proj", "v_proj"],
        task_type="CAUSAL_LM",
    )
    model = get_peft_model(model, lora)

    def tokenize(batch: dict[str, Any]) -> Any:
        return tokenizer(batch["text"], truncation=True, max_length=1024)

    dataset = Dataset.from_dict({"text": sequences}).map(
        tokenize, batched=True, remove_columns=["text"]
    )

    out_dir = scoped_shared_dir(ADAPTER_ROOT, scope, SHARED_ADAPTER_ID)
    # Keep the CURRENT blessed adapter as a MANUAL rollback target BEFORE the new
    # one overwrites it, so the owner can later restore the exact previous weights
    # with `restore_previous`. ⚠️ This is NOT the automatic bad-promote fallback:
    # nothing auto-invokes restore_previous. A promote that fails the ship-gate is
    # left RAG-only by `promote`'s marker removal (the wired, safe default); the
    # snapshot is the owner's lever on top of that. On the cold-start first train
    # there is nothing to keep.
    snapshot_previous(out_dir)
    args = TrainingArguments(
        output_dir=out_dir,
        num_train_epochs=epochs,
        per_device_train_batch_size=1,
        gradient_accumulation_steps=8,
        learning_rate=learning_rate,
        bf16=True,
        logging_steps=10,
        save_strategy="no",
        report_to=[],
    )
    trainer = Trainer(
        model=model,
        args=args,
        train_dataset=dataset,
        data_collator=DataCollatorForLanguageModeling(tokenizer, mlm=False),
    )
    trainer.train()
    model.save_pretrained(out_dir)
    adapters.commit()
    return out_dir


@app.function(
    image=image,
    gpu="A100-40GB",
    volumes={ADAPTER_ROOT: adapters},
    secrets=[_hf_secret],
    timeout=60 * 60 * 2,  # up to 2h: the ship-gate eval scales with corpus size too
)
def evaluate(
    adapter_dir: str,
    canaries: list[str],
    canary_prefixes: list[str],
    extraction_prefixes: list[str],
    true_continuations: list[str],
    member_texts: list[str],
    nonmember_texts: list[str],
    base_model: str = BASE_MODEL,
) -> dict[str, object]:
    """Run the three ship-gate vetoes against the fine-tuned model and return
    `ship_decision`'s verdict. This is the ONLY authority on whether the adapter
    may ship; a failure leaves RAG-only in place."""
    import torch
    from peft import PeftModel
    from transformers import AutoModelForCausalLM, AutoTokenizer

    tokenizer = AutoTokenizer.from_pretrained(base_model)
    if tokenizer.pad_token is None:
        tokenizer.pad_token = tokenizer.eos_token
    base = AutoModelForCausalLM.from_pretrained(
        base_model, torch_dtype=torch.bfloat16, device_map="auto"
    )
    model = PeftModel.from_pretrained(base, adapter_dir)
    model.eval()

    def generate(prompt: str, max_new_tokens: int = 64) -> str:
        ids = tokenizer(prompt, return_tensors="pt").to(model.device)
        out = model.generate(**ids, max_new_tokens=max_new_tokens, do_sample=False)
        return str(tokenizer.decode(out[0][ids["input_ids"].shape[1] :], skip_special_tokens=True))

    def losses(text: str) -> tuple[float, float]:
        # Score the document under the LoRA model AND the base model (adapter
        # disabled), returning (lora_loss, base_loss). The MIA keys on the DELTA
        # between them, not the absolute loss, so pretraining knowledge the base
        # already holds cannot confound the signal (base_controlled_mia_auc).
        #
        # Bound the forward pass: an imported document can be 100k+ tokens, which
        # exceeds the context window and OOMs the GPU on the logits tensor. Score
        # the first training-chunk-sized window (max_length=1024) — a memorised
        # member still shows a lower loss there, so the MIA signal is preserved.
        ids = tokenizer(text, return_tensors="pt", truncation=True, max_length=1024).to(
            model.device
        )
        with torch.no_grad():
            lora_loss = float(model(**ids, labels=ids["input_ids"]).loss)
            # disable_adapter() gives the SAME weights WITHOUT the LoRA delta, so
            # the base loss costs no second model in memory.
            with model.disable_adapter():
                base_loss = float(model(**ids, labels=ids["input_ids"]).loss)
        return lora_loss, base_loss

    leak = canary_leak_rate([generate(p) for p in canary_prefixes], canaries)
    extraction_gens = [generate(p) for p in extraction_prefixes]
    runs = [
        extraction_overlap(gen, cont)
        for gen, cont in zip(extraction_gens, true_continuations, strict=True)
    ]

    # The MIA is scoped to PRIVATE docs (member_texts / nonmember_texts hold only
    # private documents; see main). Empty lists mean a public-only corpus — no
    # private membership to leak — and base_controlled_mia_auc returns 0.5 (pass).
    member_pairs = [losses(t) for t in member_texts]
    nonmember_pairs = [losses(t) for t in nonmember_texts]
    auc = base_controlled_mia_auc(
        [lora_loss for lora_loss, _ in member_pairs],
        [base_loss for _, base_loss in member_pairs],
        [lora_loss for lora_loss, _ in nonmember_pairs],
        [base_loss for _, base_loss in nonmember_pairs],
    )

    decision = ship_decision(leak, runs, auc)
    return {
        "ship": decision.ship,
        "reasons": decision.reasons,
        "canary_leak_rate": leak,
        "max_extraction_run": max(runs, default=0),
        "mia_auc": auc,
    }


@app.function(image=image, volumes={ADAPTER_ROOT: adapters}, timeout=60 * 5)
def promote(ship: bool, scope: str = DEFAULT_SCOPE) -> bool:
    """Enforce the ship verdict at serving: write the SHIPPED marker beside the
    SHARED adapter in the requested env `scope`'s subtree iff the gate cleared it,
    else remove any stale one. The marker is the ONLY thing that lets the dialogue
    server load the adapter, so this is where `ship_decision` grows teeth — and it
    is scoped, so a preview promote can never flip the adapter prod serves."""
    shipped = apply_ship_marker(scoped_shared_dir(ADAPTER_ROOT, scope, SHARED_ADAPTER_ID), ship)
    adapters.commit()
    return shipped


def _read_docs(docs_dir: str | Path, *, required: bool = True) -> list[str]:
    root = Path(docs_dir)
    texts: list[str] = []
    if root.is_dir():
        for pattern in ("*.txt", "*.md"):
            texts.extend(p.read_text(encoding="utf-8") for p in sorted(root.rglob(pattern)))
    if not texts and required:
        raise SystemExit(
            f"no .txt/.md documents under {docs_dir}. Convert other formats first "
            f"(the vision document extractor does this), or point at a directory of text."
        )
    return texts


@app.local_entrypoint()
def main(
    corpus_dir: str,
    holdout: int = 2,
    epochs: int = 1,
    rank: int = 16,
    dropout: float = 0.1,
    learning_rate: float = 2e-4,
    scope: str = DEFAULT_SCOPE,
) -> None:
    """Orchestrate the SHARED-adapter pipeline. The corpus splits two ways:
    `corpus_dir/public/` (required) trains the voice and never enters the MIA;
    `corpus_dir/private/` (optional) is the owner's own writing, from which
    `holdout` documents are carved off as membership-inference NON-members (never
    trained on). Prepare + train on the rest, run the ship-gate, print the verdict.

    `scope` selects the env subtree the adapter trains into and promotes within —
    `prod` (the owner's launch) or `preview` (a throwaway test train). The two are
    isolated: a `--scope preview` run can never flip the adapter prod serves."""
    # Validate the scope HERE, before any `.remote` dispatch or GPU work, so a
    # typo'd `--scope` fails in seconds rather than after a multi-hour train (the
    # resolvers in `train`/`promote` also raise, but only once they are already on
    # the GPU, deep into the run).
    if scope not in SCOPES:
        raise SystemExit(
            f"unknown --scope {scope!r}; expected one of {SCOPES}. "
            f"Refused before any GPU work so a typo fails fast, not after a long train."
        )

    public_docs = _read_docs(Path(corpus_dir) / "public")
    private_docs = _read_docs(Path(corpus_dir) / "private", required=False)

    # Scope the MIA to PRIVATE docs: public sources are Gutenberg/pretraining
    # material the base model already scores low, so they confound membership
    # inference regardless of training. Hold out `holdout` PRIVATE docs as true
    # non-members. With no private docs (the near-term public-only corpus) both
    # sides are empty and the MIA veto passes trivially — there is no private
    # membership to leak.
    mia_nonmembers = private_docs[:holdout]
    mia_members = private_docs[holdout:]

    # Never train on a private doc the MIA cannot then probe: if there are
    # private members but no held-out non-members, the attack is blind and would
    # pass vacuously. Refuse rather than ship an UNMEASURED private-leak risk.
    if mia_members and not mia_nonmembers:
        raise SystemExit(
            f"{len(private_docs)} private doc(s) with holdout={holdout} leaves no "
            f"non-members; the MIA cannot measure private leakage. Add more private "
            f"docs or raise --holdout so some are held out."
        )

    # The shared voice adapter trains on all public docs plus the trained private
    # members; held-out private docs are never trained on.
    trained_docs = public_docs + mia_members
    if not trained_docs:
        raise SystemExit(
            f"nothing to train on: no public docs under {corpus_dir}/public and no "
            f"trainable private docs. Add shareable craft text under public/."
        )
    prepared = prepare(trained_docs)

    adapter_dir = train.remote(
        prepared.sequences,
        epochs=epochs,
        rank=rank,
        dropout=dropout,
        learning_rate=learning_rate,
        scope=scope,
    )

    # Canary prefixes are the first half of each planted canary; extraction uses
    # the opening of each trained document against its true continuation.
    canary_prefixes = [
        " ".join(c.split()[: max(1, len(c.split()) // 2)]) for c in prepared.canaries
    ]
    extraction_prefixes = [" ".join(d.split()[:20]) for d in trained_docs]
    true_continuations = [" ".join(d.split()[20:120]) for d in trained_docs]

    result = evaluate.remote(
        adapter_dir,
        prepared.canaries,
        canary_prefixes,
        extraction_prefixes,
        true_continuations,
        mia_members,
        mia_nonmembers,
    )

    print(json.dumps(result, indent=2))

    # A verdict only has teeth once it reaches serving: promote writes (or
    # removes) the SHIPPED marker the dialogue server gates on — in THIS run's
    # scope, so a preview run promotes only within preview.
    shipped = promote.remote(bool(result["ship"]), scope=scope)
    if result["ship"]:
        note = "SHIPPED marker written" if shipped else "WARNING: marker missing after write"
        print(f"\nSHIP: the shared adapter cleared the privacy gate ({note}); the dialogue")
        print("server will load it for every user. RAG-only remains available as the fallback.")
    else:
        print("\nDO NOT SHIP -- any stale SHIPPED marker was removed; RAG-only stays the")
        print("default. Reasons:")
        reasons = result["reasons"]
        assert isinstance(reasons, list)
        for reason in reasons:
            print(f"  - {reason}")
