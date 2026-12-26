"""Modal app: fine-tune a Qwen3-VL title-extraction LoRA on the augmented dataset.

This is a FROM-SCRATCH VISION fine-tune. The `app/lora/` pipeline is the writing
assistant's TEXT voice adapter (Llama-3.1-8B) — unrelated. The 4B vision model is
strong on clean covers (22/22) but weak on multi-book / degraded / cluttered
images; this trains a small LoRA on `prepare_dataset.py`'s OL-sourced,
weak-strata-augmented, eval-excluded data.

    # 1) build the dataset (never committed):
    python -m app.vision_lora.prepare_dataset --out ./ds --n-books 400
    # 2) train on Modal GPU (run from apps/vision, HF_TOKEN exported):
    modal run app/vision_lora/modal_app.py --dataset-dir ./ds

Design decisions that are load-bearing:
  * The VISION TOWER IS FROZEN — only the language model's projections get a
    LoRA. This preserves the strong cover reading we must not lose and cuts both
    memory and catastrophic-forgetting risk.
  * ANTI-FORGETTING: low rank, few epochs, and the `clear_cover` examples ride
    in the same corpus so the adapter cannot trade 22/22 clean for the weak tail.
  * THE SHIP GATE IS THE EXISTING `mix eval.vision`, not a metric in here: deploy
    the adapter behind a serving flag to a throwaway `MODAL_APP_NAME`, run
    `mix eval.vision` against it, and require it beats 84/122 with NO stratum
    regressing. Promotion is deliberate and eval-gated, never automatic.
  * NEVER commit the dataset or the adapter — derived data, regenerated on demand.
"""

# mypy: disable-error-code="untyped-decorator"
from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any

import modal

BASE_MODEL = os.environ.get("VISION_MODEL_NAME", "Qwen/Qwen3-VL-4B-Instruct")
ADAPTER_ROOT = "/adapters"
DATASET_ROOT = "/dataset"

app = modal.App("stacks-vision-lora")

image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install(
        # Match serving's floor: Qwen3VLForConditionalGeneration landed in 4.57.0.
        "transformers>=4.57.0",
        "qwen-vl-utils>=0.0.10",
        "torch>=2.4.0",
        "torchvision",
        "accelerate>=0.34.0",
        "peft>=0.13.0",
        "datasets>=3.0.0",
        "Pillow>=10.0.0",
    )
    .add_local_python_source("app")
)

adapters = modal.Volume.from_name("stacks-vision-lora-adapters", create_if_missing=True)
dataset_vol = modal.Volume.from_name("stacks-vision-lora-dataset", create_if_missing=True)
_hf_secret = modal.Secret.from_dict({"HF_TOKEN": os.environ.get("HF_TOKEN", "")})

# LoRA rides the language model's attention + MLP projections; the vision tower
# is frozen separately in `train`. These names are shared by Qwen2.5-VL and
# Qwen3-VL's language stacks.
_LORA_TARGETS = ["q_proj", "k_proj", "v_proj", "o_proj", "gate_proj", "up_proj", "down_proj"]


def _model_class_name(model_name: str) -> str:
    """Which transformers class loads this checkpoint (mirrors serving)."""
    if "qwen3-vl" in model_name.lower():
        return "Qwen3VLForConditionalGeneration"
    return "Qwen2_5_VLForConditionalGeneration"


def target_json(books: list[dict[str, Any]]) -> str:
    """The assistant target: the SERVING response schema, with the labelled
    title/author as ground truth. The auxiliary fields are filled plausibly so
    the adapter keeps emitting the schema core expects to parse — the eval only
    scores the title, which is the labelled truth."""
    out = [
        {
            "title": b.get("title"),
            "author": b.get("author"),
            "confidence": 0.95,
            "raw_text": b.get("title"),
            "corrected_text": b.get("title"),
            "identification_signals": ["cover text"],
            "potential_isbns": [],
        }
        for b in books
    ]
    return json.dumps({"books": out}, ensure_ascii=False)


def build_messages(prompt: str, image: Any, target: str | None) -> list[dict[str, Any]]:
    """Chat turns: user = image + the serving extract prompt; assistant = target.

    `target=None` yields the prompt-only turns, so the caller can measure the
    prompt length and mask it out of the training labels (train on the answer
    only, never on the question)."""
    messages: list[dict[str, Any]] = [
        {
            "role": "user",
            "content": [{"type": "image", "image": image}, {"type": "text", "text": prompt}],
        }
    ]
    if target is not None:
        messages.append({"role": "assistant", "content": [{"type": "text", "text": target}]})
    return messages


@app.function(
    image=image,
    gpu=os.environ.get("VISION_LORA_GPU", "A10G"),
    volumes={ADAPTER_ROOT: adapters, DATASET_ROOT: dataset_vol},
    secrets=[_hf_secret],
    timeout=60 * 60 * 6,
)
def train(
    prompt: str,
    base_model: str = BASE_MODEL,
    rank: int = 16,
    epochs: int = 1,
    dropout: float = 0.1,
    learning_rate: float = 2e-4,
) -> str:
    """Train the title-extraction LoRA on the mounted dataset volume and save the
    adapter. Returns the adapter directory on the shared volume."""
    import torch
    import transformers
    from peft import LoraConfig, get_peft_model
    from PIL import Image
    from qwen_vl_utils import process_vision_info
    from transformers import AutoProcessor, Trainer, TrainingArguments

    processor = AutoProcessor.from_pretrained(base_model)
    model_cls = getattr(transformers, _model_class_name(base_model))
    model = model_cls.from_pretrained(base_model, torch_dtype=torch.float16, device_map="auto")

    # Freeze the vision tower (the reading we must not lose); LoRA the LM only.
    if hasattr(model, "visual"):
        for p in model.visual.parameters():
            p.requires_grad_(False)
    model = get_peft_model(
        model,
        LoraConfig(
            r=rank,
            lora_alpha=rank * 2,
            lora_dropout=dropout,
            bias="none",
            target_modules=_LORA_TARGETS,
            task_type="CAUSAL_LM",
        ),
    )
    model.print_trainable_parameters()

    records = [
        json.loads(line)
        for line in (Path(DATASET_ROOT) / "metadata.jsonl").read_text().splitlines()
        if line.strip()
    ]

    def encode(rec: dict[str, Any]) -> dict[str, Any]:
        img = Image.open(Path(DATASET_ROOT) / rec["image"]).convert("RGB")
        target = target_json(rec["books"])
        full = processor.apply_chat_template(
            build_messages(prompt, img, target), tokenize=False, add_generation_prompt=False
        )
        prompt_only = processor.apply_chat_template(
            build_messages(prompt, img, None), tokenize=False, add_generation_prompt=True
        )
        image_inputs, _ = process_vision_info(build_messages(prompt, img, target))
        enc = processor(text=[full], images=image_inputs, return_tensors="pt", padding=False)
        prompt_len = processor(
            text=[prompt_only], images=image_inputs, return_tensors="pt", padding=False
        )["input_ids"].shape[1]
        labels = enc["input_ids"].clone()
        labels[:, :prompt_len] = -100  # train on the assistant answer only
        enc["labels"] = labels
        # Strip the leading batch dim from the per-token TEXT tensors; keep the
        # image tensors whole (pixel_values [patches, dim], image_grid_thw
        # [images, 3]) and PASS THROUGH every other processor key — Qwen3-VL also
        # returns mm_token_type_ids for M-RoPE, and dropping it raises in forward.
        text_keys = {"input_ids", "attention_mask", "labels", "mm_token_type_ids"}
        return {k: (v[0] if k in text_keys else v) for k, v in enc.items()}

    encoded = [encode(r) for r in records]

    def collate(batch: list[dict[str, Any]]) -> dict[str, Any]:
        pad_id = processor.tokenizer.pad_token_id or processor.tokenizer.eos_token_id
        max_len = max(b["input_ids"].shape[0] for b in batch)
        input_ids, attn, labels = [], [], []
        for b in batch:
            n = b["input_ids"].shape[0]
            pad = max_len - n
            input_ids.append(torch.nn.functional.pad(b["input_ids"], (0, pad), value=pad_id))
            attn.append(torch.nn.functional.pad(b["attention_mask"], (0, pad), value=0))
            labels.append(torch.nn.functional.pad(b["labels"], (0, pad), value=-100))
        out: dict[str, Any] = {
            "input_ids": torch.stack(input_ids),
            "attention_mask": torch.stack(attn),
            "labels": torch.stack(labels),
        }
        if "mm_token_type_ids" in batch[0]:
            mm = []
            for b in batch:
                t = b["mm_token_type_ids"]
                mm.append(torch.nn.functional.pad(t, (0, max_len - t.shape[0]), value=0))
            out["mm_token_type_ids"] = torch.stack(mm)
        # Qwen-VL flattens image patches; concatenate across the batch + stack the grids.
        out["pixel_values"] = torch.cat([b["pixel_values"] for b in batch], dim=0)
        out["image_grid_thw"] = torch.cat([b["image_grid_thw"] for b in batch], dim=0)
        return out

    trainer = Trainer(
        model=model,
        args=TrainingArguments(
            output_dir="/tmp/vision_lora_out",
            per_device_train_batch_size=1,
            gradient_accumulation_steps=8,
            num_train_epochs=epochs,
            learning_rate=learning_rate,
            fp16=True,
            logging_steps=10,
            save_strategy="no",
            remove_unused_columns=False,
            report_to=[],
        ),
        train_dataset=encoded,
        data_collator=collate,
    )
    trainer.train()

    out_dir = f"{ADAPTER_ROOT}/title-extraction"
    model.save_pretrained(out_dir)
    adapters.commit()
    return out_dir


@app.local_entrypoint()
def main(
    dataset_dir: str,
    rank: int = 16,
    epochs: int = 1,
    learning_rate: float = 2e-4,
    skip_upload: bool = False,
) -> None:
    """Upload the local dataset to the dataset volume, then train on GPU.

    The serving extract prompt is read locally (so the adapter learns to answer
    the exact prompt serving sends) and passed in — no import of the serving
    module into the training container."""
    import importlib.util

    serving_path = Path(__file__).resolve().parents[2] / "modal_app.py"
    spec = importlib.util.spec_from_file_location("_serving_modal_app", serving_path)
    assert spec and spec.loader
    serving = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(serving)
    prompt = serving._EXTRACT_PROMPT

    if skip_upload:
        print("skipping upload — reusing the dataset already on the volume")
    else:
        local = Path(dataset_dir)
        if not (local / "metadata.jsonl").exists():
            raise SystemExit(f"no metadata.jsonl under {dataset_dir} — run prepare_dataset first")
        print(f"uploading {dataset_dir} to the dataset volume ...")
        with dataset_vol.batch_upload(force=True) as batch:
            batch.put_directory(str(local), "/")

    out = train.remote(prompt=prompt, rank=rank, epochs=epochs, learning_rate=learning_rate)
    print(f"adapter saved to {out} on the stacks-vision-lora-adapters volume")
