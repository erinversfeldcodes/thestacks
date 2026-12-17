# mypy: disable-error-code="untyped-decorator"
"""Modal serving for the dialogue model: scale-to-zero with per-session DEMAND
WAKE, and NO idle keep-warm.

The responsiveness ruling bans paying to stay warm, so there is no scheduled
ping and no always-on replica: `min_containers` defaults to 0, a container spins
up on the first request of an editing session, and `scaledown_window` bills only
a short idle tail before it scales back to zero. This serves on the EXISTING
scale-to-zero GPU family (A10G), as the issue requires.

The base model answers by default. The ONE shared platform LoRA adapter (the
voice layer, served to every user — per-user adapters are deferred for cost) is
loaded ONLY behind a SHIPPED marker written when the privacy ship-gate cleared
it — the gate's verdict is honoured at the serving seam, not merely recorded, so
a failed or un-evaluated adapter never serves. RUN BY THE OWNER on Modal.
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
# The ONE shared platform adapter, served to every user. Must match
# `SHARED_ADAPTER_ID` in app/lora/modal_app.py (the writer); a mismatch would
# silently keep a cleared adapter from ever serving.
SHARED_ADAPTER_ID = "shared"

# Env-isolation of the shared adapter. The volume is shared preview↔prod, so the
# adapter lives under a per-scope subtree: prod serves ONLY `/adapters/prod/...`,
# a preview train/promote writes ONLY `/adapters/preview/...`. Prod therefore can
# never resolve, let alone load, a preview-built adapter — the boundary that did
# not exist when both wrote `/adapters/shared`. The scope is a DEPLOY-TIME input
# (the deploy sets it); it is injected into the GPU container's runtime env below
# so `complete` reads the same value the deploy chose. Mirrors
# `app.lora.promote.scoped_shared_dir`; `test_lora_promote.py` pins them together.
SCOPES = ("prod", "preview")
ARTIFACT_SCOPE = os.environ.get("ARTIFACT_SCOPE", "prod")
if ARTIFACT_SCOPE not in SCOPES:
    raise ValueError(f"unknown ARTIFACT_SCOPE {ARTIFACT_SCOPE!r}; expected one of {SCOPES}")


def _scoped_shared_dir(scope: str) -> str:
    """The shared adapter dir for one env scope: `/adapters/<scope>/shared`.
    An unrecognised scope raises rather than falling back to prod — a typo that
    resolved to prod would reopen the preview↔prod bleed this split closes."""
    if scope not in SCOPES:
        raise ValueError(f"unknown artifact scope {scope!r}; expected one of {SCOPES}")
    return f"{ADAPTER_ROOT}/{scope}/{SHARED_ADAPTER_ID}"


# GPU trial toggle (deploy-time). A10G runs the 8B in bf16 (the default). A T4 is
# ~3x cheaper but Turing: no bf16, and 16 GB can't hold an fp16 8B plus its KV
# cache — so a T4 deploy loads the 8B in 4-bit (nf4, fp16 compute), ~5-6 GB. This
# is the cheap-GPU evidence run; set DIALOGUE_GPU=T4 to take it, nothing else.
_GPU = os.environ.get("DIALOGUE_GPU", "A10G")
_4BIT = _GPU == "T4" or os.environ.get("DIALOGUE_4BIT", "0") == "1"
SHIPPED_MARKER = "SHIPPED"

# A hard ceiling on one turn's generation length. The front door defaults the
# window to a coaching-answer size, but a caller (or a future one) asking for a
# much larger window would make a single warm turn run long and bill for it; the
# GPU method clamps to this regardless, so cost and latency per turn are bounded.
# Set above the core's coaching-answer window so a normal turn is never truncated.
_MAX_NEW_TOKENS_CEILING = 1024

# A per-call execution timeout on the GPU completion. Generation is already
# bounded by the token ceiling above, so this guards a HUNG dispatch (a CUDA
# stall, a wedged container) rather than a runaway decode: without it a stuck
# call runs to Modal's much longer default, holding the GPU and billing. Chosen
# generously so a cold weight-load plus a full capped generation completes well
# within it; the HTTP front door enforces its own, shorter, warm-turn budget.
_COMPLETE_TIMEOUT_S = 300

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
        # Only used on a T4 (4-bit) deploy; harmless weight on the A10G image.
        "bitsandbytes==0.44.1",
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
    gpu=_GPU,
    volumes={ADAPTER_ROOT: adapters},
    # The gated checkpoint is baked into the image, so a start needs no token for
    # the weights; the secret is kept here so the tokenizer/config paths can still
    # authenticate if a fetch is ever needed.
    #
    # ARTIFACT_SCOPE is injected the same way DIALOGUE_APP_NAME reaches the web
    # container: it is a DEPLOY-TIME value, absent from the GPU container's runtime
    # env unless carried in. `complete` reads it at runtime to resolve the adapter
    # subtree, so a prod deploy serves the prod adapter and a preview deploy the
    # preview one — never the other's.
    secrets=[_hf_secret, modal.Secret.from_dict({"ARTIFACT_SCOPE": ARTIFACT_SCOPE})],
    # Per-session demand wake, no keep-warm: min_containers stays 0 (nothing runs
    # between sessions). The blog editor fires a warm-up (`ready/0`) the moment an
    # author opens it, so the model is loading while they write; this idle tail
    # then keeps it warm across a normal writing session rather than scaling to
    # zero 60s later and making their first question pay a cold start. The tail
    # bills A10G while idle, so it is a few minutes, not a scheduled always-on.
    scaledown_window=300,
    # Bound a hung GPU dispatch (see `_COMPLETE_TIMEOUT_S`): a stalled call is
    # killed here rather than running to Modal's much longer default.
    timeout=_COMPLETE_TIMEOUT_S,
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
        if _4BIT:
            # T4 trial: 4-bit nf4 with fp16 compute (Turing has no bf16). device_map
            # "auto" places the single quantized copy on the one GPU.
            from transformers import BitsAndBytesConfig

            quant = BitsAndBytesConfig(
                load_in_4bit=True,
                bnb_4bit_quant_type="nf4",
                bnb_4bit_compute_dtype=torch.float16,
            )
            self.model = AutoModelForCausalLM.from_pretrained(
                BASE_MODEL, quantization_config=quant, device_map="auto"
            )
        else:
            self.model = AutoModelForCausalLM.from_pretrained(
                BASE_MODEL, torch_dtype=torch.bfloat16, device_map="auto"
            )

    @modal.method()
    def ready(self) -> bool:
        """A no-inference warm-up. Being a method on the class, invoking it wakes a
        container and runs `@enter load/0` (the weight load) if one is not already
        warm, then returns immediately. The blog editor's warm-up spawns this so
        the GPU is hot by the time the author asks — without generating anything
        (no tokens, no cost beyond the wake the author's turn would pay anyway)."""
        return True

    @modal.method()
    def complete(
        self,
        prompt: str,
        user_id: str | None = None,
        max_new_tokens: int = 256,
        system: str | None = None,
    ) -> str:
        """Generate a completion. The ONE shared platform adapter is applied for
        EVERY user ONLY when a SHIPPED marker sits beside it (the ship-gate
        cleared it); otherwise the base model serves, which is the RAG-only
        default. `user_id` is retained in the request contract (telemetry, and
        the deferred per-user adapter) but no longer selects an adapter — the
        voice is shared across all authors.

        The turn is rendered through the model's CHAT TEMPLATE — an optional
        `system` turn (the coaching + no-verbatim rules) and the `user` turn
        (grounding + draft + question) — NOT concatenated into one raw string. Fed
        a flat transcript, an instruct model echoes its own instructions back and
        then runs past its answer into invented "Author:"/"Help:" turns; the
        template keeps the rules in the system role (which Llama-3.1-Instruct does
        not echo) and closes the assistant turn on ``<|eot_id|>``. ``stop_strings``
        is the belt to that end-of-turn braces — a stray turn label ends the
        generation even if a terminator token is missed."""
        import torch

        # Clamp the requested window to the hard ceiling (defence in depth for a
        # direct caller — the front door clamps too). `max(1, …)` keeps a zero or
        # negative request from asking the model for no tokens.
        max_new_tokens = max(1, min(max_new_tokens, _MAX_NEW_TOKENS_CEILING))

        model = self.model
        # Resolve the adapter subtree for THIS deploy's scope. Use the module-level
        # ARTIFACT_SCOPE, which was read from the injected container env AND
        # validated against SCOPES at import — not a fresh `os.environ.get` here,
        # which would re-read the same value unvalidated and could silently diverge
        # from the one the module already checked. Prod reads `/adapters/prod/shared`;
        # a preview reads `/adapters/preview/shared`. Prod never forms the preview path.
        shared_dir = _scoped_shared_dir(ARTIFACT_SCOPE)
        if os.path.exists(f"{shared_dir}/{SHIPPED_MARKER}"):
            from peft import PeftModel

            model = PeftModel.from_pretrained(self.model, shared_dir)

        messages = []
        if system:
            messages.append({"role": "system", "content": system})
        messages.append({"role": "user", "content": prompt})

        inputs = self.tokenizer.apply_chat_template(
            messages,
            add_generation_prompt=True,
            return_tensors="pt",
            return_dict=True,
        ).to(model.device)

        # Llama-3.1-Instruct closes its turn on <|eot_id|>, which bare `eos` does
        # not cover — include both so generation stops at the end of the reply.
        eot = self.tokenizer.convert_tokens_to_ids("<|eot_id|>")
        terminators = [t for t in (self.tokenizer.eos_token_id, eot) if isinstance(t, int)]

        prompt_len = inputs["input_ids"].shape[1]
        with torch.no_grad():
            out = model.generate(
                **inputs,
                max_new_tokens=max_new_tokens,
                do_sample=False,
                eos_token_id=terminators,
                pad_token_id=self.tokenizer.pad_token_id,
                stop_strings=["\nAuthor:", "\nHelp:"],
                tokenizer=self.tokenizer,
            )
        return str(self.tokenizer.decode(out[0][prompt_len:], skip_special_tokens=True))


# apps/vision/app — mounted so the web container can import the shared
# `app.services.hmac_auth` dependency. It reaches `DialogueModel` by name via
# `modal.Cls.from_name` (see app/dialogue/web.py), not by importing it from here.
_APP_DIR = Path(__file__).resolve().parent.parent

# ⬛ THE HTTP FRONT DOOR RUNS ON CPU, NEVER THE GPU IMAGE. A light container with
# only fastapi + the shared `app` package: no torch, no transformers, no model
# weights. It dispatches to `DialogueModel` via `.remote.aio`, so the GPU wakes
# on demand and scales back to zero — the front door staying warm costs CPU
# cents, not GPU dollars.
_web_image = (
    modal.Image.debian_slim(python_version="3.12")
    .pip_install(
        "fastapi==0.139.0",
        "starlette==1.3.1",
        "uvicorn[standard]==0.41.0",
        "pydantic==2.10.4",
        "pydantic-settings==2.7.1",
        # Pinned exactly (not `>=`) so the web container's Modal client matches
        # the version this repo deploys with (apps/vision/requirements.txt); a
        # floating `>=` could pull a newer, drifted client into the front door.
        "modal==1.5.5",
    )
    .add_local_dir(str(_APP_DIR), remote_path="/app/app")
)


@app.function(
    image=_web_image,
    # The SAME secret the vision sidecar uses, so `VISION_HMAC_SECRET` — and
    # therefore the token scheme `verify_hmac` checks — is identical on both
    # services.
    secrets=[
        modal.Secret.from_name("thestacks-vision"),
        # Bake the per-preview app name into the web container's RUNTIME env, so
        # _complete's modal.Cls.from_name resolves THIS deployed app rather than
        # the "stacks-dialogue" default — DIALOGUE_APP_NAME is otherwise only a
        # deploy-time variable and absent at runtime.
        modal.Secret.from_dict({"DIALOGUE_APP_NAME": DIALOGUE_APP_NAME}),
    ],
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
