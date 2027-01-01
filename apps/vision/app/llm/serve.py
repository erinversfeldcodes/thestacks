# mypy: disable-error-code="untyped-decorator"
"""Modal serving for the general TEXT-LLM: scale-to-zero, demand-wake, no idle
keep-warm — the same shape as the dialogue app one directory over.

This serves the text-completion callers that the Together account could not
(it has no serverless access): the writing-assistant **eval judge**, **source
scoring**, and **book association**. One open model (Qwen2.5-32B-Instruct,
Apache-2.0) stronger than the 8B dialogue model, so a judge is not grading its
own size class. 4-bit (nf4, fp16 compute) so the 32B fits an A10G; a GPU memory
snapshot restores it in seconds instead of reloading ~18 GB on every wake.

RUN BY THE OWNER on Modal. See docs/ai-inference.md.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import TYPE_CHECKING

import modal

if TYPE_CHECKING:
    from typing import Any

BASE_MODEL = "Qwen/Qwen2.5-32B-Instruct"

# Preview deploys get their own app via the env name (same isolation the vision
# and dialogue apps use); the default is the production name.
LLM_APP_NAME = os.environ.get("LLM_APP_NAME", "stacks-llm")

app = modal.App(LLM_APP_NAME)


def _download_model() -> None:
    """Bake the weights into the image at build time so a cold start loads them
    from local disk rather than re-downloading ~65 GB of checkpoint on every wake
    (which would run past the caller's timeout)."""
    from huggingface_hub import snapshot_download

    snapshot_download(BASE_MODEL)


# Qwen2.5 is an open checkpoint, but the bake still runs through the same HF
# token path as the dialogue image for parity; absent, it fetches anonymously.
_hf_secret = modal.Secret.from_dict({"HF_TOKEN": os.environ.get("HF_TOKEN", "")})

image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install(
        "torch==2.5.1",
        "transformers==4.46.3",
        "accelerate==1.1.1",
        "bitsandbytes==0.44.1",
    )
    .run_function(_download_model, secrets=[_hf_secret])
)

# GPU memory snapshot: snapshot the loaded (quantized) model so a scale-to-zero
# container RESTORES it in seconds instead of reloading the 4-bit weights and
# paying the CUDA warm-up on every demand wake. DIALOGUE_GPU_SNAPSHOT=0 is a
# shared kill-switch if it misbehaves (same env var the dialogue app reads).
_SNAPSHOT = os.environ.get("DIALOGUE_GPU_SNAPSHOT", "1") != "0"

_cls_kwargs: dict[str, Any] = {}
if _SNAPSHOT:
    _cls_kwargs["enable_memory_snapshot"] = True
    _cls_kwargs["experimental_options"] = {"enable_gpu_snapshot": True}


@app.cls(
    image=image,
    gpu="A10G",
    secrets=[_hf_secret],
    # Per-use demand wake, no keep-warm: min_containers stays 0. The judge runs
    # once per deploy (a burst of grades, then idle) and the workers fire on
    # sparse events, so the short idle tail beats re-waking within a burst while
    # still scaling to zero between them.
    scaledown_window=120,
    # ⬛ BURSTS MUST QUEUE, NOT FAN OUT. Core's Oban `default` queue (concurrency
    # 10) fires one scoring call per public source, and with no cap Modal's
    # answer to 10 queued requests is 10 cold A10Gs each paying the multi-minute
    # 32B load — measured live: ten containers spawned in one minute while the
    # E2E suite's wall time doubled waiting on them. Two warm containers clear
    # the same burst faster than ten cold ones, at a fifth of the GPU spend.
    max_containers=2,
    **_cls_kwargs,
)
class LLMModel:
    # snap=True runs the load DURING snapshot creation when enabled, so a restored
    # container skips it; harmless when snapshots are off.
    @modal.enter(snap=_SNAPSHOT)
    def load(self) -> None:
        import torch
        from transformers import AutoModelForCausalLM, AutoTokenizer, BitsAndBytesConfig

        self.tokenizer = AutoTokenizer.from_pretrained(BASE_MODEL)
        if self.tokenizer.pad_token is None:
            self.tokenizer.pad_token = self.tokenizer.eos_token
        # 4-bit nf4 with fp16 compute — the only way a 32B fits an A10G's 24 GB.
        quant = BitsAndBytesConfig(
            load_in_4bit=True,
            bnb_4bit_quant_type="nf4",
            bnb_4bit_compute_dtype=torch.float16,
        )
        self.model = AutoModelForCausalLM.from_pretrained(
            BASE_MODEL, quantization_config=quant, device_map="auto"
        )

    @modal.method()
    def ready(self) -> bool:
        """A no-inference wake: invoking it starts a container and runs `@enter
        load/0` if none is warm, then returns. Lets the deploy warm the judge
        before the eval's first grade without generating anything."""
        return True

    @modal.method()
    def complete(self, prompt: str, max_new_tokens: int = 512) -> str:
        """One completion. The prompt is a single instruction, so it goes through
        the model's chat template as a user turn — greedy decode for a stable,
        reproducible grade/score."""
        import torch

        messages = [{"role": "user", "content": prompt}]
        text = self.tokenizer.apply_chat_template(
            messages, tokenize=False, add_generation_prompt=True
        )
        ids = self.tokenizer(text, return_tensors="pt").to(self.model.device)
        with torch.no_grad():
            out = self.model.generate(**ids, max_new_tokens=max_new_tokens, do_sample=False)
        return str(
            self.tokenizer.decode(out[0][ids["input_ids"].shape[1] :], skip_special_tokens=True)
        )


# apps/vision/app — mounted so the web container can import the shared
# `app.services.hmac_auth` dependency. It reaches `LLMModel` by name via
# `modal.Cls.from_name` (see app/llm/web.py), not by importing it from here.
_APP_DIR = Path(__file__).resolve().parent.parent

# ⬛ THE HTTP FRONT DOOR RUNS ON CPU, NEVER THE GPU IMAGE — a light container with
# only fastapi + the shared `app` package. It dispatches to `LLMModel` via
# `.remote.aio`, so the GPU wakes on demand and scales back to zero.
_web_image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install(
        "fastapi==0.139.0",
        "starlette==1.3.1",
        "uvicorn[standard]==0.41.0",
        "pydantic==2.10.4",
        "pydantic-settings==2.7.1",
        "modal>=0.73.0",
    )
    .add_local_dir(str(_APP_DIR), remote_path="/app/app")
)


@app.function(
    image=_web_image,
    # The SAME secret the vision/dialogue services use, so VISION_HMAC_SECRET —
    # and the token scheme `verify_hmac` checks — is identical across all three.
    secrets=[
        modal.Secret.from_name("thestacks-vision"),
        # Bake the per-preview app name into the web container's RUNTIME env so
        # `_complete`'s modal.Cls.from_name resolves THIS deployed app.
        modal.Secret.from_dict({"LLM_APP_NAME": LLM_APP_NAME}),
    ],
    scaledown_window=1200,
)
@modal.asgi_app()
def llm_api() -> Any:
    import sys

    sys.path.insert(0, "/app")
    from app.llm.web import app as fastapi_app

    return fastapi_app
