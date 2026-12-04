import { test, expect } from "./fixtures";
import { mintSession, injectSession } from "./helpers";

/**
 * The draft-save contract the editor lacked coverage for.
 *
 * A draft is work in progress: an author must be able to save a sentence before
 * they have titled the piece. Requiring a title to SAVE produced the "Could not
 * save post. Please try again." dead-end a reader hit on an untitled draft. So:
 *   1. an untitled draft SAVES (title/body are required to publish, not to save);
 *   2. publishing an untitled draft is refused with an ACTIONABLE message, not
 *      the generic retry line — the one publish failure the author can fix;
 *   3. once titled, the same draft publishes.
 *
 * No dialogue model is involved, so this runs on a plain core stack (unlike the
 * nudge/dialogue specs that need Modal).
 */
test("an untitled draft saves, refuses to publish with guidance, then publishes once titled", async ({
  page,
  request,
}) => {
  test.setTimeout(120000);

  const session = await mintSession(request);
  if (!session) {
    test.skip(true, "mintSession needs STACKS_E2E_TEST_HELPERS — not this stack");
    return;
  }
  await injectSession(page, session);

  await page.goto("/blog/new");

  // Dismiss the onboarding overlay if it intercepts the editor.
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }

  // (1) Body only, NO title — the shape that used to be blocked.
  await page
    .getByPlaceholder("Write your post here...")
    .fill("A first line I want to keep before I know what to call this.");
  await page.getByRole("button", { name: "Save Draft" }).click();

  // The save succeeds: the generic failure never appears, and the first save
  // flips the editor into Edit mode (the assistant input goes live).
  await expect(
    page.getByText("Could not save post. Please try again."),
  ).toHaveCount(0);
  await expect(page.locator(".writing-assistant__input")).toBeVisible({
    timeout: 30000,
  });

  // (2) Publishing the still-untitled draft is refused with guidance, not the
  // generic retry line.
  await page.getByRole("button", { name: "Publish" }).click();
  await expect(
    page.getByText("Add a title and some text before publishing."),
  ).toBeVisible({ timeout: 15000 });
  await expect(
    page.getByText("Could not publish post. Please try again."),
  ).toHaveCount(0);

  // (3) Give it a title; now it publishes.
  await page.getByPlaceholder("Post title").fill(`Titled at last ${Date.now()}`);
  await page.getByRole("button", { name: "Publish" }).click();
  await expect(
    page.getByText("Add a title and some text before publishing."),
  ).toHaveCount(0, { timeout: 15000 });
  await expect(
    page.getByRole("button", { name: /Published!|Publish/ }),
  ).toBeVisible();
});
