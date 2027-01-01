# Text-LLM Inference — Modal (Qwen2.5-32B)

Text-LLM inference for The Stacks runs on a **self-hosted, scale-to-zero Modal
service** serving an open model — the same deployment shape as the vision and
dialogue services. This replaced direct calls to Together AI.

> **Scope.** This is the *text-LLM* path (judge + scoring + association). The
> writing-assistant **dialogue** model (Llama-3.1-8B) and the **vision** model
> run on their own Modal apps; embeddings (`bge-m3`) also stay on Modal. See
> `docs/technical-architecture.md` and `docs/writing-assistant-design.md`.

## What runs on it

| Caller | File | Purpose |
|---|---|---|
| Source scoring | `apps/core/lib/stacks/workers/score_source_job.ex` | score a partner/public source |
| Book association | `apps/core/lib/stacks/workers/post_book_association_worker.ex` | link a blog post to the books it mentions |
| Writing-assistant eval judge | `apps/core/lib/stacks/writing_assistant/judge.ex` | LLM-as-judge for `mix eval.assistant --judge` |

All three call **`Stacks.AI.ModalLLMClient`** (`apps/core/lib/stacks/ai/modal_llm_client.ex`),
which implements the same `complete/2` behaviour the Together client did, so they
switch with no caller change.

## The model

**Qwen2.5-32B-Instruct** (Apache-2.0) — deliberately *stronger* than the 8B
dialogue model, so the eval judge is not grading its own size class. Served
**4-bit (nf4, fp16 compute)** so a 32B fits an **A10G** (24 GB); a **GPU memory
snapshot** restores it in seconds instead of reloading ~18 GB on every wake.

The Modal app is `apps/vision/app/llm/`:
- `serve.py` — the `LLMModel` GPU class (load / ready / `complete`) + the CPU front-door function.
- `web.py` — FastAPI `/complete` (HMAC-gated) + `/health`. No warming/countdown path: a judge or worker is a batch caller that can wear a cold start.

It reuses the shared `app.services.hmac_auth` + `VISION_HMAC_SECRET`, so the HMAC
contract is byte-for-byte identical to vision/dialogue. `ModalLLMClient` signs
`POST./complete` with the same `:vision_hmac_secret` and POSTs to `:llm_service_url`.

## Why Modal (not Together, not a dedicated endpoint)

The `VISION_TOGETHER_API_KEY` account has **no serverless chat access** — every
`POST /v1/chat/completions` returns `400 model_not_available`, so all three
callers were failing silently in prod. A Together dedicated endpoint is an
always-on GPU bill (wrong shape for a ~$50/mo project). Modal is what the stack
already uses for GPU inference, and **scale-to-zero** means cost is per-wake, not
idle. Rough cost: the judge runs ~once per deploy (one wake, ~45 grades, then
idle) ≈ **$0.05/deploy**; the workers fire on sparse events.

## Configuration

`config/runtime.exs` routes the three callers to Modal when `LLM_SERVICE_URL` is
set (falls back to the compile-time Together default otherwise, so an environment
without the service still boots):

| Env var | Config key | Meaning |
|---|---|---|
| `LLM_SERVICE_URL` | `:llm_service_url` + switches `:together_client` and `:assistant_judge_client` to `ModalLLMClient` | the deployed Modal front-door URL |
| `LLM_MODEL` | `:together_model` (default `Qwen/Qwen2.5-32B-Instruct`) | the model name recorded in `op.llm_call_log.model` |

`TogetherClient.model/0` is config-driven and the request body defaults to it, so
the sent model, the logged model, and `model/0` are **one value** — set
`:together_model` to the model the Modal app actually serves.

## Deploy & eval gate

The `llm` Modal app deploys alongside vision and dialogue in `scripts/deploy-stack.sh`,
and the deploy exports `LLM_SERVICE_URL` to the core (like `DIALOGUE_SERVICE_URL`).

Per deploy, two independent eval gates run (both fail the deploy on a regression):
- **`eval.vision`** (exists) — scores the vision VLM against labels, mechanically. **No judge.**
- **`eval.assistant --live --judge`** (to add) — runs the golden drafts through the deployed dialogue model and grades the answers with this Modal judge model.

## Status / follow-ups

- The Modal app, the client, config routing, and the model-name fix are built + unit-tested.
- **Deploy wiring** (deploy the `llm` app + add the `eval.assistant` gate in `deploy-stack.sh`) and the first live deploy are the remaining operational steps — they need the owner's Modal account.
- The `TogetherClient` module + `:together_*` config keys keep their names for now (they front the Modal client); a provider-neutral rename is a tracked follow-up. **No circuit breaker** on `ModalLLMClient` yet (batch callers lean on Oban backoff) — add `:llm_fuse` if outages warrant it.
