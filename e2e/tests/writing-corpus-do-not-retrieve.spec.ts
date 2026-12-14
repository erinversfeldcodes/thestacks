import { test, expect } from "./fixtures";
import type { Page } from "@playwright/test";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

test.beforeEach(() => {
  test.skip(
    !!process.env.SKIP_VISION,
    "Modal vision disabled to save credit (SKIP_VISION); this spec drives the live embedder and dialogue model. Re-enable by unsetting SKIP_VISION.",
  );
});

async function dismissOnboarding(page: Page): Promise<void> {
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }
}

/**
 * Send a chat turn and wait for a real assistant reply, retrying past a transient
 * transport failure (the cold first-turn Finch drop renders the "I couldn't answer
 * that just now" ERROR bubble — a `.writing-assistant__bubble--error`, not a
 * `.writing-assistant__response`). Returns once a NEW `.writing-assistant__response`
 * has rendered; throws if every attempt errored.
 */
async function sendTurnUntilReply(page: Page, prompt: string): Promise<void> {
  const responses = page.locator(".writing-assistant__response");
  const errors = page.locator(".writing-assistant__bubble--error");
  for (let attempt = 1; attempt <= 3; attempt++) {
    const before = await responses.count();
    const errBefore = await errors.count();
    await page.locator(".writing-assistant__input").fill(prompt);
    await page.locator(".writing-assistant__send").click();
    const outcome = await Promise.race([
      responses
        .nth(before)
        .waitFor({ state: "visible", timeout: 320000 })
        .then(() => "ok" as const)
        .catch(() => "pending" as const),
      errors
        .nth(errBefore)
        .waitFor({ state: "visible", timeout: 320000 })
        .then(() => "error" as const)
        .catch(() => "pending" as const),
    ]);
    if (outcome === "ok") return;
    await apiCallFromPage(page, "POST", "/api/blog/assistant/warmup", {});
  }
  throw new Error(
    "the dialogue turn errored on every attempt — a cold Finch drop that did not " +
      "recover across 3 warmed retries (preview/Modal limitation, not a feature gap)",
  );
}

// The distinctive phrase lives ONLY in the first 512-char chunk (chunks are
// fixed-width 512 chars). Marking that chunk do-not-retrieve must drop this exact
// phrase from the turn's citations; the second chunk (the Pellas ledger) never
// carries it, so a fall-through to it cannot make the absence check pass falsely.
const TARGET_PHRASE = "brass orrery of Thessaly";

const DOC =
  "The brass orrery of Thessaly hummed each equinox, its seven concentric " +
  "rings charting the migration of the glass herons across the salt flats of " +
  "Kelmar. Old Varnish the clockmaker swore the device could foretell the tide " +
  "from the tremor in its smallest gear, and the villagers of Low Kelmar set " +
  "their nets by it for thirty winters. No almanac ever matched its accuracy, " +
  "and when the orrery finally stilled the herons did not return that year, nor " +
  "the next, and the flats lay quiet as a shuttered room long after they had " +
  "gone.\n\n" +
  "Far to the south, in a ledger that touched none of this, the tax-clerk " +
  "Pellas recorded the price of candle-wax against a famine nobody could name, " +
  "his columns marching down page after page toward a sum he never dared total.";

const DRAFT =
  "I keep returning to the brass orrery of Thessaly and the glass herons of " +
  "Kelmar, and to the villagers of Low Kelmar who set their nets by it. I am " +
  "trying to work out what this image is really doing in the piece.";

const QUESTION =
  "What is the central image my draft keeps circling, and is it carrying too " +
  "much of the argument on its own?";

/**
 * The do-not-retrieve redaction, driven live end to end: a corpus chunk
 * that a draft grounds on is cited by a real dialogue turn; once that chunk is
 * marked do-not-retrieve, the same draft's turn no longer cites it.
 *
 * The citations rendered under an answered turn are its retrieved spans — the
 * decrypted corpus chunk texts (owner-only). The draft echoes the first chunk's
 * distinctive opening almost verbatim, so retrieval ranks it first and its text
 * appears as a citation; the do-not-retrieve filter at the retrieval seam then
 * removes it.
 *
 * Both the embedder (bge-m3) and the dialogue model (Llama-3.1-8B) are Modal and
 * scale to zero, so the import is retried past a cold-start 503 and each turn is
 * sent through `sendTurnUntilReply`, which retries past a cold Finch drop. Two
 * turns are sent on the SAME editor page (never reloaded, and never a second Save
 * — which would fire a nudge), so the only successful-reply exchanges are turn-1
 * then turn-2; turn-2's citations are asserted in its own exchange row.
 *
 * ANTI-VACUITY: turn-1 — the identical draft and question, before the flag — is
 * asserted to be grounded in the corpus AND to cite the target phrase. Only then
 * is the chunk redacted and the turn repeated, so turn-2's *absence* of that
 * phrase is a change produced by the flag, not by an empty or failed turn (turn-2
 * is also asserted to have reached a grounding verdict before its citations are checked).
 */
test("marking a chunk do-not-retrieve drops it from a later turn's citations", async ({
  page,
  request,
}) => {
  test.setTimeout(900000);

  const session = await mintSession(request);
  if (!session) {
    test.skip(true, "mintSession needs STACKS_E2E_TEST_HELPERS — not this stack");
    return;
  }
  await injectSession(page, session);

  const consent = await apiCallFromPage(page, "POST", "/api/gdpr/consent", {
    consent: true,
    type: "writing_assistant",
  });
  expect(consent.status, "grant writing_assistant consent").toBe(200);

  await apiCallFromPage(page, "POST", "/api/blog/assistant/warmup", {});

  // Import the document, retrying past a cold-embedder 503/500.
  const content = Buffer.from(DOC, "utf-8").toString("base64");
  const importBody = { title: `Orrery corpus ${Date.now()}`, format: "md", content };
  let workId: string | undefined;
  let chunkCount = 0;
  for (let attempt = 1; attempt <= 5 && !workId; attempt++) {
    const res = await apiCallFromPage(page, "POST", "/api/writing/import", importBody);
    if (res.status === 201) {
      const data = res.data as { work_id: string; chunks: number };
      workId = data.work_id;
      chunkCount = data.chunks;
    } else {
      await page.waitForTimeout(3000);
    }
  }
  expect(workId, "the document imported (after cold-start retries)").toBeTruthy();
  expect(chunkCount, "the document split into at least two chunks").toBeGreaterThanOrEqual(2);

  // Find the chunk whose decrypted text carries the target phrase.
  const chunksResp = await apiCallFromPage(
    page,
    "GET",
    `/api/writing/works/${workId}/chunks`,
  );
  expect(chunksResp.status, "list the work's chunks").toBe(200);
  const chunks = (chunksResp.data as { chunks: Array<{ id: string; chunk_text: string }> })
    .chunks;
  const target = chunks.find((c) => c.chunk_text.includes(TARGET_PHRASE));
  expect(target, `a chunk carries "${TARGET_PHRASE}"`).toBeTruthy();

  // Open the editor and save the draft so the assistant goes live.
  await page.goto("/blog/new");
  await dismissOnboarding(page);
  await page.getByPlaceholder("Post title").fill(`Orrery drive ${Date.now()}`);
  await page.getByPlaceholder("Write your post here...").fill(DRAFT);
  await page.getByRole("button", { name: "Save Draft" }).click();
  await expect(page.locator(".writing-assistant__input")).toBeVisible({ timeout: 30000 });

  const answeredExchanges = page
    .locator(".writing-assistant__exchange")
    .filter({ has: page.locator(".writing-assistant__response") });

  // TURN 1 (anti-vacuity): the draft grounds in the corpus and cites the chunk.
  await sendTurnUntilReply(page, QUESTION);
  const turn1 = answeredExchanges.last();
  await expect(
    turn1.locator(".writing-assistant__grounding--yes"),
    "turn 1 is grounded in the author's corpus",
  ).toBeVisible({ timeout: 10000 });
  await expect(
    turn1.locator(".writing-assistant__citation", { hasText: TARGET_PHRASE }),
    "turn 1 cites the chunk carrying the target phrase",
  ).toHaveCount(1);

  // Redact that chunk.
  const annotate = await apiCallFromPage(
    page,
    "POST",
    `/api/writing/chunks/${target!.id}/annotations`,
    { do_not_retrieve: true },
  );
  expect(annotate.status, "mark the chunk do_not_retrieve").toBe(201);

  // TURN 2: the same draft and question — but the chunk is now redacted. No new
  // Save (which would fire a nudge); just a second chat send on the same page.
  await sendTurnUntilReply(page, QUESTION);
  const turn2 = answeredExchanges.last();

  // Turn 2 reached a real grounding VERDICT (not an error bubble or a refusal):
  // the retrieval->grounding pipeline ran to completion on the identical input, so
  // the citation change below is attributable to the flag, not to an empty or failed
  // turn. The verdict may be ungrounded here (chunk 2 is unrelated by design), which
  // is why we assert the base grounding badge, not a specific polarity.
  await expect(
    turn2.locator(".writing-assistant__grounding"),
    "turn 2 produced a grounding verdict (pipeline ran, not a refusal or error)",
  ).toBeVisible({ timeout: 10000 });

  // THE REDACTION: turn 2 no longer cites the redacted chunk's phrase.
  await expect(
    turn2.locator(".writing-assistant__citation", { hasText: TARGET_PHRASE }),
    "turn 2 must not cite the redacted chunk",
  ).toHaveCount(0);
});
