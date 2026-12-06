# LLM Inference — Neon AI Gateway

Text-LLM inference for The Stacks runs through the **[Neon AI Gateway](https://neon.com/docs/ai-gateway/overview)**.
One branch-scoped Neon credential reaches an open-model catalogue (hosted on
Databricks), with scale-to-zero cost and no separate model-provider account to
manage. This replaces direct calls to Together AI.

> **Scope.** This is the *text-LLM* path only. Vision and the writing-assistant
> **dialogue** model run on **Modal** (self-hosted GPU, scale-to-zero) and are
> unaffected — see `docs/technical-architecture.md` and
> `docs/writing-assistant-design.md`. Embeddings (`bge-m3`) also stay on Modal.

## What routes through the gateway

| Caller | File | Purpose |
|---|---|---|
| Source scoring | `apps/core/lib/stacks/workers/score_source_job.ex` | score a partner/public source |
| Book association | `apps/core/lib/stacks/workers/post_book_association_worker.ex` | link a blog post to the books it mentions |
| Writing-assistant eval judge | `apps/core/lib/stacks/writing_assistant/judge.ex` | LLM-as-judge for `mix eval.assistant --judge` |

All three go through **`Stacks.AI.TogetherClient`** (`apps/core/lib/stacks/ai/together_client.ex`).
The gateway is **OpenAI-compatible**, so the client is unchanged in shape — it
just repoints via config. (The module keeps the `Together` name for now; a rename
to a provider-neutral name is a tracked follow-up — see **Naming** below.)

## Why we moved off direct Together

The `VISION_TOGETHER_API_KEY` account has **no serverless chat access** — every
`POST /v1/chat/completions` returns `400 model_not_available`, so all three
callers above were failing silently in prod. Rather than stand up an always-on
Together dedicated endpoint (wrong cost shape for a ~$50/mo project), inference
moves to the Neon AI Gateway: one credential, the open-model catalogue, and cost
that scales to zero — consistent with how vision/dialogue already run on Modal.

## Open models only

The platform uses **only open, permissively-licensed models** (see `CLAUDE.md`).
The gateway's catalogue includes proprietary models (Claude, GPT, Gemini) — **do
not select those.** Pick an **open** catalogue model (Meta Llama, Qwen, etc.) for
`NEON_AI_GATEWAY_MODEL`. Confirm a model is open and enabled via the live catalogue:

```bash
curl "$NEON_AI_GATEWAY_BASE_URL/v1/models" -H "Authorization: Bearer $NEON_AI_GATEWAY_TOKEN"
# keep entries with "enabled": true and an open "owned_by" (meta, alibaba, ...)
```

## Configuration

`config/runtime.exs` repoints the client when the gateway env vars are present,
and falls back to the direct Together config when they are absent (so an
environment that hasn't enabled the gateway still boots):

| Env var | Config key it sets | Meaning |
|---|---|---|
| `NEON_AI_GATEWAY_BASE_URL` | `:together_ai_base_url` | bare branch host; the client appends `/v1/chat/completions` |
| `NEON_AI_GATEWAY_TOKEN` | `:vision_together_api_key` | Neon bearer credential (`nt_live_…`) |
| `NEON_AI_GATEWAY_MODEL` | `:together_model` | open catalogue model id |

`TogetherClient.model/0` is config-driven (`:together_model`), and the request
body defaults to `model/0` — so the sent model, the logged model
(`op.llm_call_log.model`), and `model/0` are **one value**, which is the
single-source invariant the client's moduledoc protects.

## Enablement (account action)

The gateway is credential-gated on a **paid Neon plan** with **prepaid AI Gateway
credits**, in a supported region (the staging project `thestacks-staging` is in
`aws-us-east-1` ✓).

1. Confirm the Neon org is on a **paid plan** and has **AI Gateway credits**
   (`https://neon.com/docs/ai-gateway/prepaid-credits`).
2. Enable the gateway on the branch — either `aiGateway: true` in `neon.ts` + `neon deploy`,
   or the Neon Console → the branch's **AI Gateway** page.
3. Pull the credentials: `neon env pull` writes `NEON_AI_GATEWAY_BASE_URL` +
   `NEON_AI_GATEWAY_TOKEN`, or copy them from the Console. Set `NEON_AI_GATEWAY_MODEL`
   to a chosen open model.
4. Set all three on the deploy (and in `.env` to run `mix eval.assistant --judge`
   locally). Redeploy — the three callers now route through the gateway.

Each Neon branch has its **own** gateway host, so preview/CI branches get
branch-isolated inference, matching the database's branch isolation.

## Naming (tracked follow-up)

`Stacks.AI.TogetherClient` and the `:together_*` config keys now point at Neon,
not Together — a name that no longer matches its target. A rename to a
provider-neutral name (e.g. `Stacks.AI.LLMGateway`) across the module, behaviour,
config keys, callers, and mocks is deliberately deferred to its own change to keep
the repoint reviewable; this document is the interim source of truth for what the
names actually mean.
