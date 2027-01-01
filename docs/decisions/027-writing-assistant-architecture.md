# ADR 027: Writing Assistant Architecture (the design, as amended by what shipped)

**Status:** ACCEPTED (owner ruling 2026-11-20: "ADR 27 is acceptable").
**Amendment 2026-11-21 (owner):** the full build is scheduled as campaign wave 24, and **LoRA is IN-SCOPE for it** — overriding this ADR's original Phase-7 deferral of fine-tuning. The research's gate stands as a HARD precondition: the adapter ships only behind a canary + extraction + membership-inference eval (a 16-rep canary reproduced in full on a 7B LoRA), RAG-only remains the default, and the adapter is handled at the corpus's data classification (erasure reaches it).
**Date:** 2026-11-20 (proposed) / 2026-11-20 (accepted)
**Deciders:** Platform owner
**Technical area:** Writing assistant (Socratic editor panel), LLM platform
**Builds on:** `docs/writing-assistant-design.md` (the behaviour/RAG/eval design, which this
ADR adopts as amended below); ADR 017 (GDPR data model — delivered); ADR 026 + addendum §4
(one substrate); `docs/vision-embedding-substrate.md` (the serving story); ADR 001 (vendor
posture); the 2026-11-17 responsiveness ruling (honest waits over keep-warm spend).

---

## 1. What is being decided

The writing-assistant design document is thorough and largely right, but it predates four
decisions and deliveries that contradict parts of it. This ADR adopts the design WITH those
amendments, names the model stack as a ruled (revisitable) choice, sets the promotion rule,
and lists the preconditions that must exist before a reader sees a generated word.

## 2. The amendments (design doc § references)

1. **No second sidecar, no second GPU (§3, §13).** The doc aspires to an
   `apps/writing_assistant/` Modal sidecar. Superseded by the one-substrate ruling: dialogue
   and classification are Together API calls (no container of ours), and embeddings run on
   the EXISTING vision CPU front door per the serving story. The issue breakdown in §13
   re-scopes accordingly.
2. **No keep-warm pings (§4 "Latency Considerations").** Contradicted by the 2026-11-17
   responsiveness ruling (honest waits, never idle spend) — and moot: Together's serverless
   API has no container of ours to keep warm. Time-to-first-token via SSE stands.
3. **The data model is DELIVERED — and needs four refinements before retrieval works as
   designed.** Delivered since July: `op.embeddings` (vector(1024), HNSW, user-FK CASCADE),
   `op.book_content_chunks`, `op.blog_assistant_sessions`, `op.turn_feedback`,
   `op.retrieval_log` (with its PII-excluded staging pattern), and the `writing_assistant`
   consent type with revocation-triggered purge — §11's erasure/export claims are citations,
   not plans. NOT delivered: `op.prompt_templates`. And the live `op.embeddings` shape
   (verified 2026-11-20) lacks what the grounding contract consumes:
   (a) the CHUNK TEXT itself — nothing to retrieve as a span without re-deriving from
   source at query time, with embed-vs-display boundary drift; (b) span provenance
   (`chunk_index`/offsets) for honest citations; (c) a `model` column, so a re-embed is a
   coexisting backfill rather than a destructive one (the model-identity lesson, already
   encoded in the visual-embeddings spec). (A fourth refinement sketched here — an FTS
   side for a §7 hybrid RRF, on the `op.books` tsvector pattern — was DROPPED by §4b.2's
   at-rest ruling: a tsvector index is the corpus transcribed, so retrieval shipped
   vector-only and no FTS side was built.) Items (a)–(c) are additive, all on an
   already-cascading personal table, all under the gdpr-review lens (a content column makes
   export summarise it) — together they are migration-path item 0.
4. **The eval bar rose (§12).** The rubric stands, but promotion follows the W7e/eval
   culture as practised this campaign: a RECORDED golden-set baseline, per-dimension (never
   blended), a gate that demonstrably reds on a planted violation, and faithfulness judged
   against RETRIEVED SPANS (US-12.3.4) — never the producer's own confidence.

## 3. Model stack — ruled, with alternatives

**LOCAL-FIRST, pending the eval** (owner ruling 2026-11-20, reinforced by §4b): keep the
assistant inside our own tenancy by default, so the author's unpublished drafts never transit
a third party at inference time — the same posture the vision path already holds, and the
sharper version of it that §4b's threat model argues for. Concretely: a small open dialogue
model (Qwen3-class ~8–14B) on the existing scale-to-zero GPU family, woken per editing session
(an upload-style demand wake, NOT the idle keep-warm the responsiveness ruling banned); the
classifier and the Llama-Guard-class safety pass run local regardless (small, latency-tolerant).

- **The eval decides, not this ADR.** Build §6's golden set and `mix eval.assistant` FIRST, then
  score the local candidate AND a hosted 70B-class reference against the same rubric + billed
  cost-per-session. Local is the default and ships if it clears the per-dimension bar; a hosted
  API (Together, ADR 001's one-vendor posture) is the RECORDED FALLBACK if measurement shows the
  small local model cannot meet the Socratic bar. The choice is made on numbers, the way the
  vision model was.
- **Why not hosted-by-default:** it would send the author's private drafts to a third party at
  every turn — defensible only behind consent, and §4b makes the point that keeping it local
  makes that question disappear. The idle-tail economics that argued against a self-hosted
  dialogue model (~91 s billed per wake) are answered by the per-session demand wake + a small
  model, and are themselves what the eval's cost-per-session line measures.
- **Alternative: a second vendor for dialogue** — REJECTED: ADR 001's one-vendor-per-
  capability posture; Together already carries the association path and the budget/fuse
  machinery extends to it.
- **Cost shape, measured not guessed:** a Socratic turn is order-of a few thousand tokens
  round trip — fractions of a cent on 70B-class serverless pricing. ⚠️ The PRECISE per-turn
  cost is recorded at first light through the billed-truth machinery (the cost page's
  provider line + per-turn telemetry), not copied from a rate card into this ADR, because
  rate cards drift and bills do not lie.

## 4. Grounding contract (the product's one hard rule)

Every assistant turn is grounded in retrieval over the author's OWN corpus (their posts,
shelf intent, reading history per consent). A turn that retrieved nothing says so and asks
rather than asserts; retrieved spans are the faithfulness gate's evidence. Ghost-writing
refusal (§2's anti-sycophancy) is enforced in the output pass and red-teamed per US-12.3.3.

## 4a. The author's own corpus: ingestion and annotation (owner requirement, 2026-11-20)

The assistant's knowledge is not only what was published on the platform: the author
imports UNPUBLISHED writing (PDF, ePub, DOCX, Markdown, plain text) into their corpus,
annotates it, and the assistant grounds in it like anything else.

- **Data class: the most sensitive text the platform will hold.** Unpublished drafts are
  personal by default and intimate in practice. They enter through the DEPLOYED app's
  consent-gated path (never tooling that writes straight to the database past the consent,
  audit and purge machinery), live under the `writing_assistant` consent — revocation
  purges them with the rest — cascade on erasure, appear in export (text included,
  vectors summarised), and never reach event_log, audit payloads, or the warehouse
  (the `retrieval_log.query` exclusion pattern governs).
- **One pipeline for published and imported alike:** extraction (on the Python CPU front
  door — the PDF/ePub libraries live there naturally) → chunking per §6 → the item-0
  substrate (chunk text, span provenance, model stamp) → vector-only kNN retrieval (§4b.2). `source_type`
  distinguishes; nothing else forks.
- **Annotation is first-class, not an afterthought:** per-work and per-chunk annotations
  (topic tags, exemplar quality, DO-NOT-RETRIEVE redaction, notes) stored as structured
  data beside the chunks. The authoring tool may run locally, but it writes THROUGH the
  API as the author — annotations are corpus data with the same GDPR standing as what
  they annotate. The same mechanism authors the §6 golden set.
- **This is the LoRA path's missing substrate.** The Phase-7 expert-corpus item (adapter
  training, grant/revocation, extraction eval) was excluded for lack of exactly this
  pipeline; it stays Phase 7, but ingestion + annotation is designed so adapter training
  consumes it without rework. "Training" in v1 means retrieval grounding; fine-tuning
  remains a later, separately-ruled step.
- ⚠️ **Interaction with the §3 model question:** unpublished drafts transiting a
  third-party inference API is a materially sharper version of the privacy trade than
  published posts — weight accordingly when ruling on local-first.

## 4b. The corpus's two hard protections (owner requirement, 2026-11-20 — research-settled)

The deep-research pass is done (`reports/Protecting a private writing corpus.md`, four
cited notes under `research_notes/`). It turns both protections from aspirations into
buildable postures. The one architectural decision it forces: **keep the corpus out of
every artifact the database or a future adapter could hand an attacker.**

1. **Never verbatim — a four-layer gate, because no single mechanism suffices.** The
   assistant may surface a work's key arguments and bibliographic specifics; it may not
   reproduce the prose. A system-prompt rule alone is proven insufficient (it leaks on
   retry, and cannot see text that is in the context window), so: (a) the prompt rule;
   (b) a normalised n-gram + longest-common-substring/subsequence detector of the response
   against the RETRIEVED chunks (research anchor: ~50-token canonical verbatim threshold,
   an 8–50-token gray band, an ACS floor above ~3 words); (c) a detect→rewrite→abstain
   loop; (d) a distinctiveness/allowlist path (entropy/IDF + a structural allowlist) that
   lets bibliographic strings and paraphrased arguments through while blocking distinctive
   prose; (e) an OWNER bypass so the author reads their own text (the Gemini-RECITATION
   false-positive lesson); (f) a CoTaEval-style regression eval. DoD carries a
   planted-verbatim RED run. This is also the hard precondition for any future
   corpus-sharing — grounding for others is citations and arguments only, by construction.

2. **A breach must not read the corpus — and the naive layering is a trap.** The research's
   sharpest finding: the pgvector column is a near-complete copy of the corpus (vec2text
   recovers ~92% of 32-token inputs EXACTLY; bge-m3 being open-weights is the worst case,
   exact encoder in the attacker's hands), and a tsvector/GIN index is the corpus
   transcribed (built-in lexeme extraction). So encrypting only the chunk TEXT while
   vectors and FTS stay plaintext is "redacting the document but shipping its photocopy."
   The posture, strongest-first:
   - **Store vectors AES-GCM-encrypted and run exact brute-force kNN in application
     memory** — at this corpus's scale (10³–10⁵ chunks) this is free and removes plaintext
     vectors from the DB, its backups, and its branches entirely. This is the decisive move
     and it makes encryption-at-rest and semantic search fully compatible (the trade vendor
     schemes are still failing to buy). ⚠️ No published kNN-vs-HNSW benchmark at this scale
     — PROVE the latency on our own corpus before committing, HNSW-on-quantized as the
     fallback.
   - **Default to vector-only retrieval, NO tsvector/trgm index** over corpus text.
   - **App-layer AES-GCM (Cloak) on chunk text + sensitive metadata**, decrypt only top-k
     at prompt assembly; keep decrypted chunks out of logs, traces, caches, event_log,
     audit, warehouse, and preview branches.
   - **Dedicated least-privilege role + RLS, probed under `SET LOCAL ROLE`** (the local
     superuser-bypass lesson — an untested RLS layer is an unproven one).
   - **Erasure deletes rows AND destroys/rotates `CLOAK_KEY` for crypto-shredding**; the
     corpus IS the person under GDPR, so every copy (backups, branches, caches, any future
     adapter, eval logs) is reachable by the same erasure path.
   - Noise/rotation/shuffling are NON-defenses against an open encoder (ALGEN/ZSinvert/
     Zero2Text break them); quantization is the only cheap in-DB hardening and is
     adversarially under-tested, so it is a fallback carrying a documented residual risk,
     not the plan.

3. **LoRA is the sharpest knife — deferred, not forbidden.** A canary repeated just 16×
   reproduced in full on a LLaMA-2-7B LoRA; a hundred-document corpus over a few epochs
   crosses that threshold for EVERY document, and membership inference sits at ~0.9 AUC.
   RAG-only eliminates the weight-memorisation class entirely, which is why v1 is RAG-only.
   Any future fine-tune (the Phase-7 item) uses near-dup dedup + few epochs + low rank +
   dropout, treats the adapter at the corpus's own data classification, and ships ONLY
   behind a canary + extraction + MIA eval.

⚠️ **Proven vs uncertain (carry into the implementing issues):** PROVEN — short-chunk
inversion, geometry-obfuscation failure, tsvector extractability, microsecond top-k
decrypt cost, the 16–32-rep memorisation threshold, RAG's class-elimination. UNCERTAIN,
treat as live until measured — inversion at 256–1000-token chunks (gist-level leakage is
extrapolation), quantization vs alignment attacks, how safe a well-configured LoRA is (two
studies disagree), and the in-app-kNN latency at our scale.

## 4c. Public-source grounding (owner direction, 2026-12-03 — folded into wave 23)

§4a grounds a turn in the author's OWN writing; §4b keeps that corpus local and
encrypted. But the common case — an author synthesising books they have NOT
imported (and, by the copyright line in §4a, cannot be asked to upload) — leaves
retrieval empty and the turn honestly ungrounded. This section adds a SECOND,
clearly-separate grounding arm: **publicly-available sources** (reviews,
commentary, reference material) found via the metasearch the stack already runs,
cited with links the way a research assistant does.

**Three grounding states, never conflated.** The one-hard-rule honesty of §4
widens from two states to three, and the UI keeps them visually distinct:
1. **Grounded in your corpus** (§4a) — the turn stands on the author's own
   passages, cited. Unchanged; this is the privileged state.
2. **Drawn from public sources** — the turn stands on public results, each shown
   as a titled link + the snippet used (Perplexity-style). It MUST NOT wear the
   "your corpus" badge; a reader can always tell which kind of grounding they got.
3. **Ungrounded** — neither arm bore on the query; the gold "a question, not a
   verdict" caveat. Unchanged.

**The seam.** Reuse the stack's web search at the discovery stack's precedence —
`Stacks.Discovery.BraveClient` (a keyed API, reliable from a datacenter IP)
PRIMARY, `SearXNGClient` fallback only when Brave errors or is over budget. This
is load-bearing: SearXNG's scraping engines are bot-detected from Fly's IPs
(DuckDuckGo CAPTCHAs, Bing returns unrelated junk), so a SearXNG-only arm grounds
turns in garbage; the keyed Brave API is the real-results path. Both clients are
behaviour-mockable and circuit-breakered. The arm runs in parallel to §4a's
`Retrieval.retrieve`, inside `Assistant.respond`, and returns `{title, url,
snippet}` results that become both the dialogue's public context and the turn's
cited sources. Consent-gated on `writing_assistant`; metered under the budget
ceiling (US-12.3.1) like every other model-spend path.

**Fetch + extract review-RAG (owner RATIFIED 2026-12-03 — fetch from day one).**
v1 does not stop at snippets: it FETCHES the top result pages, EXTRACTS the
article text (boilerplate stripped), and grounds the turn in that content, citing
each source. The owner chose the fuller version over a snippets-only first cut,
so the page-fetch surface and its guard (SSRF, below) are in scope from the
START, not deferred.

**Three new hard protections (all ship-gating under §5):**
- **Copyright (mirror of §4b.1's never-verbatim, pointed outward).** The turn
  must LINK + SUMMARISE, never reproduce a source's extracted text; at most a
  short attributed quote. A new `OutputGate` check over the fetched text — the
  outward twin of `verbatim/3`.
- **Prompt injection.** A fetched public page is UNTRUSTED DATA, never
  instructions. The pipeline passes it as data, the model is told to treat source
  content as quotation to reason about — never as commands — and a source that
  tries to redirect the assistant is ignored, not obeyed.
- **SSRF / fetch safety.** A result URL is attacker-influenced (SearXNG returns
  whatever the web holds), so the fetcher refuses private / internal / loopback
  / link-local hosts and non-`http(s)` schemes, caps response size and time, and
  accepts only HTML — the public arm must never become a request-forgery
  primitive into the cluster's own network.

**Eval (§6 extension).** `OutputGate.faithfulness/2` and the `:faithfulness`
golden dimension extend to check a public-grounded turn's claims against the
PUBLIC snippets it cited, not only §4a's `chunks`. Per §5, the public arm does
not reach a reader before this gate and the two guards above exist and have
failed a planted violation at least once.

## 4d. Persisting the conversation (owner direction, 2026-12-04 — folded into wave 23)

The assistant is a thinking partner on a specific draft, so a conversation is only
useful if it is still there when the author reopens that draft. v1 kept NO
conversation: `Stacks.WritingAssistant.TurnLog` (`op.writing_assistant_turns`)
records only what a turn DID — a prompt HASH, the outcome, a span COUNT, the model,
the latency — never what it said, by construction. That is the right posture for
behavioural telemetry and it does not change. But it cannot restore a conversation,
so reopening a draft showed an empty panel. The owner ruled that this feature
warrants persisting the exchange itself.

**A SECOND, separate table — `op.assistant_conversation_turns`
(`Stacks.WritingAssistant.ConversationTurn`) — not a loosening of `TurnLog`.** The
diagnostic log stays text-free; the conversation lives in its own table, per draft
(`post_id`) and per author (`user_id`), ordered by `turn_index`. This is a
deliberate, bounded reversal of "the turn text is never stored", and it is made
safe the §4b way, not by exception to it:

- **Encrypted at rest.** The author's `prompt` and the assistant's `response` are
  `Stacks.EncryptedBinary` (AES-GCM Cloak) columns — a DB breach, a backup, or a
  branch reads ciphertext, which is exactly §4b.2's "a breach must not read it". The
  response is already the never-verbatim-gated paraphrase (§4b.1), never corpus prose.
- **The raw corpus spans are STILL not persisted.** The retrieved chunks are the
  author's own writing in the clear — the sharpest §4b surface — so they are NOT
  stored. A restored corpus-grounded turn keeps its grounding badge but carries no
  span text (the UI must not then claim "no passages bore on this"). Only the public
  sources (public web metadata, not corpus) are stored, as jsonb, for citation.
- **Crypto-shred erasure, both paths.** `user_id` FK `ON DELETE CASCADE` (account
  deletion) AND `WritingAssistantDataPurgeWorker` (consent revocation) delete the
  rows; `CLOAK_KEY` destruction/rotation shreds the ciphertext — the same erasure
  story as the corpus.
- **Export INCLUDED (unlike the diagnostic `TurnLog`).** The conversation is the
  author's own content, so `GDPR.Export.export_user_data/2` returns it decrypted
  (`writing_assistant_conversation`). The behavioural `TurnLog` stays export-excluded.
- **Consent-gated; never leaked.** Reads go through the same `writing_assistant`
  `ConsentCheck` scope; nothing reaches event_log, audit, or the warehouse. The
  jsonb `public_sources` column is declared in the erasure schema-guard's
  jsonb-governance list (public metadata, not personal).

## 4e. Shared craft-knowledge arm (owner direction, 2026-12-11)

The coach's knowledge is not only the author's own writing (§4a) and the live public
web (§4c): it also draws on a SHARED, platform-curated body of craft knowledge — how to
write well, how to interrogate a draft — available to every user. The owner authors this
(e.g. a book on writing craft) and it grounds every author's sessions.

**This is KNOWLEDGE, so it is RAG, not a fine-tune.** Baking craft content into model
weights (a LoRA) is the wrong tool: fine-tuning teaches behaviour/style, not reliable
facts — training on a craft text yields confident-but-unreliable advice (fine-tuning on
new knowledge increases hallucination), no provenance, no cheap update, and
verbatim-reproduction risk. "The coach knows how to write well" is therefore served by a
shared retrieval store, retrieved and CITED like any other grounding.

- **A THIRD retrieval arm, platform-scoped.** A store separate from the per-user corpus
  (§4a): craft chunks + embeddings + citation metadata, keyed to the PLATFORM, not a user.
  The assistant blends it with the per-user arm (§4a) and the public arm (§4c) at grounding
  time; the coach may cite a craft principle by source.
- **Different data class, different lifecycle.** This is PLATFORM CONTENT (the owner's
  craft material, deliberately shared), NOT per-user personal data. So it is NOT in the
  per-user erasure path, is NOT per-user `CLOAK`-encrypted, and does not appear in a user's
  export — it is the same for everyone and governed as platform content, not as a user's
  PII. (The owner's IP remains the owner's; access = grounding-for-all, cited.)
- **Indexed on content-change, never on deploy (§6a).** The craft embeddings are persistent
  data, (re)built only when the owner adds or revises craft content — a deploy READS the
  store, never re-embeds it. Cheap: embedding is a one-time CPU op per content change;
  retrieval is in-DB kNN.
- **Rights + copyright gate.** The shared store holds only content the owner has the right
  to distribute; RAG's retrieve-quote-CITE posture (short cited spans, never the whole text
  in weights) is the rights-friendly one, and the §4c never-verbatim gate
  (`OutputGate.verbatim/3`) applies to craft-grounded turns too.

**Amended 2026-12-11 — craft is the owner's CONFIDENTIAL IP.** The owner ruled the craft
content is confidential IP, not merely shared-non-secret. This SUPERSEDES the "not
Cloak-encrypted / plaintext like `op.book_content_chunks`" posture above: `op.craft_knowledge`
IS encrypted at rest (`CLOAK` AES-GCM over `chunk_text` + the vector, mirroring §4b.2's
per-user posture), so a DB breach reads ciphertext, not the craft content. Encryption forgoes
the plaintext ANN index, so retrieval is in-app kNN over the decrypted craft vectors —
acceptable for a bounded craft library, a scale concern to revisit if it grows large. It
remains PLATFORM content (not per-user PII): still outside the per-user erasure path and a
user's export; the confidentiality is about the owner's IP at rest, not per-user privacy.

## 5. Preconditions (no reader sees generated text before these exist)

| Precondition | Story | State |
|---|---|---|
| Budget ceiling on the Together path | US-12.3.1 | GAP — fuse exists, budget does not |
| Call log / replay | US-12.3.2 | future-spec |
| Guardrails + red-team record | US-12.3.3 | spec; LlamaGuard inline is the start, not the record |
| Faithfulness measurement | US-12.3.4 | spec |
| Verbatim-overlap gate (§4b.1) | the guardrails child | spec — planted-verbatim red required |
| Corpus threat model + at-rest posture (§4b.2) | `reports/Protecting a private writing corpus.md` → #593's schema work | research SETTLED 2026-11-20: encrypted-vectors + in-app kNN, no FTS, crypto-shred erasure |
| Public-arm copyright gate (§4c) | the guardrails child | the never-verbatim gate pointed outward — `OutputGate.verbatim/3` over the fetched public text; planted-verbatim red required before a reader sees a public-grounded turn |
| Public-arm SSRF + injection guards (§4c) | the guardrails child | `PublicSources.safe_url?/1` rejects non-`http(s)` and private/loopback/link-local/CGNAT/metadata hosts before any fetch; extraction is `Floki.text` over the parsed doc, so scripts/markup are dropped and source prose is framed as quotation, never instructions |
| Public-arm faithfulness (§4c) | US-12.3.4 | `OutputGate.faithfulness/2` extends to check a public-grounded turn's claims against the cited PUBLIC snippets, not only §4a's chunks |
| Consent gating | ADR 017 / `ConsentCheck` | DELIVERED |
| Retrieval substrate | serving story | DELIVERED (embeddings producer is part of the build) |

## 6. Promotion rule (numeric, wired, able to fail)

- A golden set (owner-authored dialogues, per §12's rubric dimensions) with a RECORDED
  per-dimension baseline before any UI ships; regressions per-dimension refuse promotion.
- Faithfulness: every golden turn's claims traceable to its retrieved spans; the gate reds
  on a planted unfaithful output (the planted run quoted in the implementing issue's DoD).
- The gate lives beside `mix eval.vision` / `mix eval.cascade` as `mix eval.assistant`,
  sandboxed the same way, refusal semantics shared (INCOMPLETE is never a verdict).
- The §4c public arm extends the same rule outward: faithfulness is checked against the
  cited PUBLIC snippets (not only §4a's retrieved spans), the gate reds on a planted
  unfaithful public-grounded output, and the copyright gate (`OutputGate.verbatim/3` over
  the fetched source text) reds on planted verbatim from a public source.

### 6a. Artifact promotion & rollout — preview → prod (owner direction, 2026-12-11)

§6's eval gate is the quality bar; this fixes HOW a model or data artifact crosses from
preview to prod, so a preview-built artifact can never serve prod unproven.

**Deploys ship CODE; model/data artifacts are promoted separately.** The base/judge/vision
models, a LoRA adapter, and the §4e craft index are not git artifacts — they are persistent
data (Modal volumes / DB). They reach prod by a DELIBERATE, GATED promote action, never
automatically on a code deploy.

- **One version in prod, env-isolated.** Each artifact has a PREVIEW scope (build + test)
  and a PROD scope (the one blessed version prod serves). Prod never auto-reads a preview
  artifact. (Today the LoRA adapter volume is shared preview↔prod with no boundary — this
  closes that hole.)
- **The promote is gated, atomic, reversible.** Promote = (1) run the §6 benchmark eval
  (+ the privacy ship-gate for a LoRA) against the candidate; (2) require MEETS-OR-EXCEEDS
  the recorded prod baseline on every dimension; (3) atomically flip the prod version and
  record the new baseline (model-stamped, so a new version re-proves itself); (4) keep the
  previous prod version for instant rollback.
- **The eval is a HARD prod gate.** As `EVAL_VISION_REQUIRED=1` already blocks a regressing
  vision deploy, `EVAL_ASSISTANT_REQUIRED=1` blocks a regressing assistant promotion — wired
  once a trustworthy live+judge baseline is recorded (report-only until then).
- **A gate is only as good as its metrics.** The privacy ship-gate's MIA is scoped to the
  author's PRIVATE documents (public-domain membership is not a privacy harm),
  base-controlled (the candidate's loss delta vs the base model, so pretraining knowledge —
  e.g. public-domain texts the base already saw — cannot confound it), and over an adequate
  hold-out (MIA at hold-out 2 is a coarse, knob-insensitive artifact). The threshold stays
  strict; it is not loosened to accommodate a confounded reading. For a SHARED adapter the
  stakes rise — it serves every user, so any PRIVATE content it trained on could leak to
  anyone; a public-only shared corpus keeps this gate moot, and putting private content into
  a shared adapter is a deliberate, gated choice.

**The shared model is customised by BOTH arms + a shared LoRA.** Knowledge comes from RAG
(§4e shared craft + §4c public); voice/behaviour from a SHARED baseline LoRA (plus the
coaching prompt for stance). Knowledge is never a LoRA's job — that is always RAG.

**LoRA splits by scope (owner direction, 2026-12-11):**
- **SHARED baseline LoRA — in scope now.** The existing #636 pipeline, re-scoped from
  per-user to PLATFORM: one adapter, trained on the shared corpus (see the public/private
  split below), served to EVERY user, retrained only when the shared corpus changes. Cost
  is bounded (~$3 per occasional retrain, not per-user, not per-write), so it rides this
  §6a gate + promote now. It earns its keep only if it beats the coaching PROMPT on voice,
  so RAG + prompt are proven first.
- **PER-USER LoRA — deferred.** Matching an individual author's tone over time is N
  adapters — the real budget sink — and waits for a cheaper path (A10G + QLoRA) and a
  demonstrated win.

**Cost posture.** The RAG arms (§4a per-user, §4e shared craft) are the cheap,
always-available core — embedding is one-time CPU, retrieval ~free. The shared LoRA is an
occasional ~$3 retrain; the per-user LoRA is the deferred, recurring cost.

**Initial launch / cold-start (e.g. wave 23).** The first prod version of each artifact is
established by a COORDINATED release — the deliberate exception to "promotion is decoupled
from deploy." The code merge deploys the serving code + models (eval-gated via
`EVAL_*_REQUIRED`), and the data artifacts (the shared LoRA, the §4e craft index) are
promoted preview→prod in the SAME release, because the feature's first prod appearance needs
its models to land with it. The FIRST promote RECORDS the baseline (there is no prior
version to regress from) once the eval runs cleanly and the privacy gate passes; every
promote AFTER it follows the normal decoupled, no-regression rule. Prerequisite: a real
(non-placeholder) eval baseline must be recorded first — `check-assistant-promoted.sh`
blocks promotion while the baseline is a placeholder.

## 7. Migration path

§13's issue breakdown re-scoped by the amendments: (0) the four schema refinements above +
`op.prompt_templates` + the imported-works and annotation tables (§4a), as one gdpr-reviewed
migration change; (1) embeddings producer on the existing substrate + backfill (model-stamped
per refinement c); (1a) ingestion + annotation tooling (§4a; filed as its own issue); (2) retrieval — vector-only in-app kNN (§4b.2), not the hybrid/RRF search originally sketched; (3) the budget
precondition (US-12.3.1); (4) `mix eval.assistant` + golden set; (5) the editor panel +
SSE streaming (riding the upload stream's ack-first pattern); (6) guardrails/observability
per their stories. Each lands as its own scoped issue at build time; none starts before
this ADR is ruled.

## Ruling

**ACCEPTED by the platform owner, 2026-11-20 ("ADR 27 is acceptable").**

- [x] Adopt the design-as-amended (sections 2–4) — YES, including §4a (import + annotate the
  author's own writing) and §4b (never-verbatim + breach-unreadable, research-settled).
- [x] Model stack (§3) — **LOCAL-FIRST, pending the eval**, per the owner's repeated request to
  keep both the book-recognition and writing-assistant systems inside our own tenancy. A hosted
  API is the recorded fallback the eval may select; it is not the default.
- [x] Preconditions list (section 5) binding before first reader exposure — YES.
- [x] Promotion rule (section 6) — YES; it is also the mechanism that decides §3's local-vs-hosted
  question on measured per-dimension quality + billed cost-per-session.
- [x] Sequencing — build children (§7, incl. migration item 0's schema refinements, the ingestion
  + annotation pipeline #593, and `mix eval.assistant` before any reader sees generated text) may
  now be filed; the LoRA path stays Phase-7 and separately ruled.

⚠️ Recorded interpretation: the owner's "acceptable" is read as local-first for §3 (not Together-
as-originally-drafted), because the owner twice asked to keep these systems local and §4b's research
reinforced it; accepting the ADR against that stated preference would have contradicted it. Flagged
here so it can be corrected if the owner meant accept-as-originally-drafted.
