import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

test.beforeEach(() => {
  test.skip(
    !!process.env.SKIP_VISION,
    "Modal vision disabled to save credit (SKIP_VISION); this spec drives a live dialogue model. Re-enable by unsetting SKIP_VISION."
  );
});

/**
 * Drives a REAL dialogue turn end to end: a successful answer (not the error
 * fallback), the grounding badge that accompanies it, and the per-turn feedback
 * round-trip.
 *
 * This asserts what the older panel spec could not: that older spec only waited
 * for a response bubble to appear, and the "I couldn't answer that just now"
 * error fallback IS a response bubble — so a dialogue model that errors on every
 * turn kept the suite green. Here the answer must be non-empty AND must not be
 * that fallback, so a broken dialogue model turns this red.
 */
test("the assistant answers a real turn, shows grounding, and takes feedback", async ({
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

  // A minted user has no placements, so the onboarding overlay opens over the
  // editor; its backdrop intercepts clicks, so dismiss it before touching the
  // form. It opens asynchronously, so wait for it rather than checking instantly.
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }

  await page.getByPlaceholder("Post title").fill(`Dialogue drive ${Date.now()}`);
  await page
    .getByPlaceholder("Write your post here...")
    .fill(
      "The moors at dawn were the truest teacher I had. I want to argue that attention is a form of devotion.",
    );
  await page.getByRole("button", { name: "Save Draft" }).click();

  const input = page.locator(".writing-assistant__input");
  await expect(input).toBeVisible({ timeout: 30000 });

  // An analysis prompt (not a ghost-writing request) gets a real coaching answer.
  await input.fill("What's the strongest line of argument in my draft so far?");
  await page.locator(".writing-assistant__send").click();

  const response = page.locator(".writing-assistant__response").first();
  await expect(response).toBeVisible({ timeout: 320000 }); // generous: the Modal dialogue scales to zero, so the first turn pays a cold-start model load

  // The real-answer assertion: a non-empty answer that is NOT the error fallback.
  await expect(response).not.toContainText("I couldn't answer that just now");
  const answer = (await response.innerText()).trim();
  expect(answer.length, "the answer is a real, non-trivial response").toBeGreaterThan(10);

  // The turn shows its grounding (grounded in the corpus, or honestly ungrounded).
  await expect(
    page.locator(".writing-assistant__grounding").first(),
  ).toBeVisible({ timeout: 10000 });

  // The per-turn feedback round-trips to the server and acknowledges.
  const useful = page.getByRole("button", { name: /Useful/i }).first();
  await expect(useful).toBeVisible({ timeout: 10000 });
  await useful.click();
  await expect(page.getByText(/Noted/i).first()).toBeVisible({ timeout: 15000 });
});
