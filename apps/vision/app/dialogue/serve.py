# mypy: disable-error-code="untyped-decorator"
"""Modal serving for the dialogue model: scale-to-zero with per-session DEMAND
WAKE, and NO idle keep-warm.

The responsiveness ruling bans paying to stay warm, so there is no scheduled
ping and no always-on replica: `min_containers` defaults to 0, a container spins
up on the first request of an editing session, and `scaledown_window` bills only
a short idle tail before it scales back to zero. This serves on the EXISTING
scale-to-zero GPU family (A10G), as the issue requires.

The base model answers by default. A user's LoRA adapter is loaded ONLY behind a
SHIPPED marker written when the privacy ship-gate cleared it — the gate's verdict
is honoured at the serving seam, not merely recorded, so a failed or un-evaluated
adapter never serves. RUN BY THE OWNER on Modal.
"""

from __future__ import annotations

import os
from pathlib import Path
from typing import TYPE_CHECKING

import modal

if TYPE_CHECKING:
    from typing import Any

BASE_MODEL = "meta-llama/Llama-3.1-8B-Instruct"
ADAPTER_ROOT = "/adapters"
SHIPPED_MARKER = "SHIPPED"

# The app name is read from the environment so a preview deploy gets its OWN
# dialogue app rather than overwriting the shared one — the same isolation the
# vision app gets from `MODAL_APP_NAME`. The default is the production name, so
# an unparameterised deploy is unchanged.
DIALOGUE_APP_NAME = os.environ.get("DIALOGUE_APP_NAME", "stacks-dialogue")

app = modal.App(DIALOGUE_APP_NAME)


def _download_model() -> None:
    """Bake the base-model weights into the image at build time, so a cold
    container start loads them from local disk instead of re-downloading the
    whole checkpoint on every demand wake — which otherwise runs past the
    caller's request timeout. The checkpoint is HF-gated, so the fetch uses the
    build-time token from `_hf_secret`; a container start then needs no network
    for the weights."""
    from huggingface_hub import snapshot_download

    snapshot_download(BASE_MODEL)


# The base model is HF-gated: both the build-time bake above and any runtime
# fetch need a read token. It is injected at deploy time from the environment
# (the deploy selects the preview or prod token), never committed to the repo.
_hf_secret = modal.Secret.from_dict({"HF_TOKEN": os.environ.get("HF_TOKEN", "")})

image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install(
        "torch==2.5.1",
        "transformers==4.46.3",
        "peft==0.13.2",
        "accelerate==1.1.1",
    )
    .run_function(_download_model, secrets=[_hf_secret])
)

adapters = modal.Volume.from_name("stacks-lora-adapters", create_if_missing=True)

# GPU memory snapshot: snapshot the loaded model so a scale-to-zero container
# RESTORES it in seconds instead of reloading the 8B weights and paying the CUDA
# warm-up on every demand wake — the term that otherwise makes the 8B cold start
# minutes rather than the seconds the vision 4B sees. The vision app carries this
# as an off-by-default knob; the dialogue turns it ON (the 8B cold start is the
# whole problem), with DIALOGUE_GPU_SNAPSHOT=0 as a kill-switch if it misbehaves.
_SNAPSHOT = os.environ.get("DIALOGUE_GPU_SNAPSHOT", "1") != "0"

_cls_kwargs: dict[str, Any] = {}
if _SNAPSHOT:
    _cls_kwargs["enable_memory_snapshot"] = True
    _cls_kwargs["experimental_options"] = {"enable_gpu_snapshot": True}


@app.cls(
    image=image,
    gpu="A10G",
    volumes={ADAPTER_ROOT: adapters},
    # The gated checkpoint is baked into the image, so a start needs no token for
    # the weights; the secret is kept here so the tokenizer/config paths can still
    # authenticate if a fetch is ever needed.
    secrets=[_hf_secret],
    # Per-session demand wake, no keep-warm: min_containers is left at its default
    # of 0 (nothing runs between sessions), and the container bills only this idle
    # tail after the last request before scaling to zero. No scheduled ping.
    scaledown_window=60,
    **_cls_kwargs,
)
class DialogueModel:
    # snap=True runs the load DURING snapshot creation when enabled, so a restored
    # container skips it; it is harmless when snapshots are off.
    @modal.enter(snap=_SNAPSHOT)
    def load(self) -> None:
        import torch
        from transformers import AutoModelForCausalLM, AutoTokenizer

        self.tokenizer = AutoTokenizer.from_pretrained(BASE_MODEL)
        if self.tokenizer.pad_token is None:
            self.tokenizer.pad_token = self.tokenizer.eos_token
        self.model = AutoModelForCausalLM.from_pretrained(
            BASE_MODEL, torch_dtype=torch.bfloat16, device_map="auto"
        )

    @modal.method()
    def complete(self, prompt: str, user_id: str | None = None, max_new_tokens: int = 256) -> str:
        """Generate a completion. A user's adapter is applied ONLY when a SHIPPED
        marker sits beside it (the ship-gate cleared it); otherwise the base model
        serves, which is the RAG-only default."""
        import os

        import torch

        model = self.model
        if user_id and os.path.exists(f"{ADAPTER_ROOT}/{user_id}/{SHIPPED_MARKER}"):
            from peft import PeftModel

            model = PeftModel.from_pretrained(self.model, f"{ADAPTER_ROOT}/{user_id}")

        ids = self.tokenizer(prompt, return_tensors="pt").to(model.device)
        with torch.no_grad():
            out = model.generate(**ids, max_new_tokens=max_new_tokens, do_sample=False)
        return str(
            self.tokenizer.decode(out[0][ids["input_ids"].shape[1] :], skip_special_tokens=True)
        )


# apps/vision/app — mounted so the web container can import the shared
# `app.services.hmac_auth` dependency and this module's `DialogueModel`.
_APP_DIR = Path(__file__).resolve().parent.parent

# ⬛ THE HTTP FRONT DOOR RUNS ON CPU, NEVER THE GPU IMAGE. A light container with
# only fastapi + the shared `app` package: no torch, no transformers, no model
# weights. It dispatches to `DialogueModel` via `.remote()`, so the GPU wakes on
# demand and scales back to zero — the front door staying warm costs CPU cents,
# not GPU dollars.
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
    # The SAME secret the vision sidecar uses, so `VISION_HMAC_SECRET` — and
    # therefore the token scheme `verify_hmac` checks — is identical on both
    # services.
    secrets=[modal.Secret.from_name("thestacks-vision")],
    # The CPU front door is cheap to keep warm; staying up removes an ASGI cold
    # start from a reader's first turn. The money is in the GPU window above,
    # which keeps its own short scaledown.
    scaledown_window=1200,
)
@modal.asgi_app()
def dialogue_api() -> Any:
    import sys

    sys.path.insert(0, "/app")
    from app.dialogue.web import app as fastapi_app

    return fastapi_app
