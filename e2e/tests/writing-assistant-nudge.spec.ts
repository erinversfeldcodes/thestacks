import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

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

  // The save fires a proactive nudge; it renders as an assistant turn. Generous
  // wait: the scale-to-zero dialogue model may be cold on the first turn.
  const response = page.locator(".writing-assistant__response").first();
  await expect(response).toBeVisible({ timeout: 320000 });
  await expect(response).not.toContainText("I couldn't answer that just now");
  const nudge = (await response.innerText()).trim();
  expect(nudge.length, "the nudge is a real, non-trivial prompt").toBeGreaterThan(10);

  // It was proactive: no user turn preceded it (I never sent a chat message).
  await expect(page.locator(".writing-assistant__bubble--user")).toHaveCount(0);
});
