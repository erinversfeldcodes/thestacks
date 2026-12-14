import { test, expect } from "./fixtures";
import type { Page } from "@playwright/test";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

test.beforeEach(() => {
  test.skip(
    !!process.env.SKIP_VISION,
    "Modal vision disabled to save credit (SKIP_VISION); this spec drives a live dialogue turn. Re-enable by unsetting SKIP_VISION.",
  );
});

/** Dismiss the global onboarding overlay a placement-free user gets, which
 * otherwise intercepts clicks. */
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
 * transport failure. The Modal dialogue model scales to zero and its first warm-up
 * can drop the turn (the known cold first-turn Finch drop), which renders the
 * "I couldn't answer that just now" ERROR bubble — a `.writing-assistant__bubble
 * --error`, NOT a `.writing-assistant__response`. A real answer (or a coaching
 * refusal) always renders a `.writing-assistant__response`; so this waits for a
 * NEW `.writing-assistant__response`, and on an error bubble re-warms and resends.
 * Returns the index the new response landed at; throws if every attempt errored.
 */
async function sendTurnUntilReply(page: Page, prompt: string): Promise<number> {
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
    if (outcome === "ok") return before;
    // Cold-drop (or "pending" hang): re-warm the model and try again.
    await apiCallFromPage(page, "POST", "/api/blog/assistant/warmup", {});
  }
  throw new Error(
    "the dialogue turn errored on every attempt — a cold Finch drop that did not " +
      "recover across 3 warmed retries (preview/Modal limitation, not a feature gap)",
  );
}

/**
 * The writing-assistant session lifecycle, driven live (#653): an author holds a
 * real dialogue turn in the blog editor, that turn opens a session, the session
 * shows up on the management page, and deleting it there removes it.
 *
 * ANTI-VACUITY: the session list is asserted EMPTY before the chat, so the item
 * appearing afterwards is this turn's session and not pre-existing data; and the
 * deletion's "it's gone" is checked against a list that demonstrably held the
 * item a step earlier.
 */
test("a chat turn opens a session, which is listed on the management page and can be deleted", async ({
  page,
  request,
}) => {
  test.setTimeout(600000);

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

  // PRECONDITION (anti-vacuity): no sessions yet.
  await page.goto("/settings/writing-assistant");
  await expect(
    page.getByText("You have no writing-assistant sessions yet."),
  ).toBeVisible({ timeout: 30000 });

  // Wake the scale-to-zero dialogue model while we set up the draft.
  await apiCallFromPage(page, "POST", "/api/blog/assistant/warmup", {});

  await page.goto("/blog/new");
  await dismissOnboarding(page);

  await page.getByPlaceholder("Post title").fill(`Session drive ${Date.now()}`);
  await page
    .getByPlaceholder("Write your post here...")
    .fill(
      "I want to argue that silence is a kind of attention, and I keep reaching for the image of an empty reading room at dusk.",
    );
  await page.getByRole("button", { name: "Save Draft" }).click();

  await expect(page.locator(".writing-assistant__input")).toBeVisible({ timeout: 30000 });

  // A genuine coaching question (not a ghost-writing request) gets a real turn.
  await sendTurnUntilReply(page, "What is the strongest thread of argument in my draft so far?");
  const reply = (await page.locator(".writing-assistant__response").last().innerText()).trim();
  expect(reply.length, "the turn produced a real, non-trivial reply").toBeGreaterThan(10);

  // SEE IT: the turn opened a session, now listed on the management page.
  await page.goto("/settings/writing-assistant");
  await dismissOnboarding(page);
  const items = page.locator(".wa-sessions__item");
  await expect(items).toHaveCount(1, { timeout: 30000 });

  // DELETE IT: confirm, then the item is gone and the empty state returns.
  const item = items.first();
  await item.getByRole("button", { name: "Delete" }).click();
  await item.getByRole("button", { name: "Confirm delete" }).click();

  await expect(page.locator(".wa-sessions__item")).toHaveCount(0, { timeout: 15000 });
  await expect(
    page.getByText("You have no writing-assistant sessions yet."),
  ).toBeVisible();
});
