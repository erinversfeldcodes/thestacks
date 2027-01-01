import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

test.beforeEach(() => {
  test.skip(
    !!process.env.SKIP_VISION,
    "Modal vision disabled to save credit (SKIP_VISION); this spec drives a live dialogue model. Re-enable by unsetting SKIP_VISION."
  );
});

/**
 * Drives the proactive Socratic nudge: saving a draft is "a natural pause" that
 * fires one nudge (Editor fires `nudgeRequest` on save), generated through the
 * same dialogue model as the chat. The nudge renders as an assistant turn with
 * NO preceding user bubble — that absence is what distinguishes it from a chat
 * reply, so this proves the nudge appeared proactively, not in answer to a send.
 */
test("saving a draft surfaces a proactive nudge from the dialogue model", async ({
  page,
  request,
}) => {
  test.setTimeout(420000);

  const session = await mintSession(request);
  if (!session) throw new Error("mint failed");
  await injectSession(page, session);

  const consent = await apiCallFromPage(page, "POST", "/api/gdpr/consent", {
    consent: true,
    type: "writing_assistant",
  });
  expect(consent.status, "grant writing_assistant consent").toBe(200);

  await page.goto("/blog/new");

  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }

  await page.getByPlaceholder("Post title").fill(`Nudge drive ${Date.now()}`);
  await page
    .getByPlaceholder("Write your post here...")
    .fill(
      "I keep circling the same claim — that attention is a form of devotion — without ever testing it against a counter-example.",
    );
  await page.getByRole("button", { name: "Save Draft" }).click();

  // The first save creates the post and switches to Edit mode (the chat input
  // goes live). The proactive nudge fires only on a save made in Edit mode, so a
  // second save is what triggers it.
  const input = page.locator(".writing-assistant__input");
  await expect(input).toBeVisible({ timeout: 30000 });
  // The save button's label is state-dependent (it reads "Draft saved!" after the
  // first save), so match it label-agnostically for the Edit-mode second save.
  await page.getByRole("button", { name: /Draft saved|Save Draft/ }).click();

  // The nudge renders as an assistant turn. Generous wait for a cold restore.
  const response = page.locator(".writing-assistant__response").first();
  await expect(response).toBeVisible({ timeout: 320000 });
  await expect(response).not.toContainText("I couldn't answer that just now");
  const nudge = (await response.innerText()).trim();
  expect(nudge.length, "the nudge is a real, non-trivial prompt").toBeGreaterThan(10);

  // It was proactive: the turn carries the nudge's own "Reflecting on your draft"
  // prompt — not a message I typed (I never sent a chat) — which identifies it as
  // the save-triggered nudge rather than a chat reply.
  await expect(page.getByText("Reflecting on your draft")).toBeVisible();
});
