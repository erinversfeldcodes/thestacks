import { test, expect } from "./fixtures";
import { mintSession, injectSession } from "./helpers";

/**
 * Saving a new draft must not strand the author on a blank editor when they
 * press Back.
 *
 * The first save of a NEW post returns its id, and the shell swaps the URL from
 * /blog/new to /blog/:id/edit with `Nav.replaceUrl` — a REPLACE, not a push. So
 * /blog/new leaves no history entry of its own: pressing Back steps over the
 * editor to wherever the author came from, rather than re-opening a fresh,
 * empty /blog/new form and appearing to lose the draft.
 *
 * This proves the replace, not merely that nothing broke:
 *   1. we are genuinely at /blog/new before saving (so the absence check after
 *      Back is non-vacuous);
 *   2. the save moves us to /blog/:id/edit (the replace happened);
 *   3. Back lands on the archive we came from — NOT /blog/new;
 *   4. the draft itself persisted: re-opening it shows the body we saved.
 *
 * No dialogue model is involved, so this runs on a plain core stack. It needs a
 * running stack and the STACKS_E2E_TEST_HELPERS session mint; without them it
 * SKIPS, like the sibling blog-draft specs. It is not run locally — it runs
 * against a preview.
 */
test("saving a new draft replaces /blog/new so Back does not strand the author on a blank editor", async ({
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

  // A real prior history entry (a full document load) for Back to return to.
  await page.goto("/blog");
  await page.goto("/blog/new");
  await expect(page).toHaveURL(/\/blog\/new$/);

  // Dismiss the onboarding overlay if it intercepts the editor.
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }

  const body = `A draft I started and want to keep — ${Date.now()}`;
  await page.getByPlaceholder("Post title").fill(`Back-nav draft ${Date.now()}`);
  await page.getByPlaceholder("Write your post here...").fill(body);
  await page.getByRole("button", { name: "Save Draft" }).click();

  // (2) The save replaces the URL with the saved draft's editor URL.
  await expect(page).toHaveURL(/\/blog\/[^/]+\/edit$/, { timeout: 30000 });
  const draftUrl = page.url();
  expect(draftUrl).not.toContain("/blog/new");

  // (3) Back steps over the editor to the archive — /blog/new is not on the
  // stack, so we never land on a blank new-post form.
  await page.goBack();
  await expect(page).toHaveURL(/\/blog$/, { timeout: 30000 });
  await expect(page).not.toHaveURL(/\/blog\/new/);

  // (4) The draft persisted: re-opening its editor shows the body we saved, so
  // "Back didn't blank it" is about a real, still-present draft.
  await page.goto(draftUrl);
  await expect(page.getByPlaceholder("Write your post here...")).toHaveValue(
    body,
    { timeout: 30000 },
  );
});
