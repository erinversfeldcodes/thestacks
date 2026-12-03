import { test, expect } from "./fixtures";
import type { Page } from "@playwright/test";
import { mintSession, injectSession } from "./helpers";

/**
 * The author's own-content lifecycle — the gaps the blog-domain audit found and
 * this branch fixes:
 *
 *   #652  the editor REPLACES the URL with /blog/:id/edit on the first save, so a
 *         saved draft is bookmarkable and survives a reload (it used to strand on
 *         /blog/new and be lost).
 *   #650  "Your posts" (/blog/mine) lists the author's OWN drafts (with a Draft
 *         badge) and published posts — the only surface a saved draft is
 *         reachable from (the public archive shows published posts only).
 *   #651  the owner can delete their own post behind a confirm, and is routed
 *         back to "Your posts".
 *
 * Auth is a minted `.test`-domain session (no `:auth` bucket, no real login).
 */

async function skipOnboarding(page: Page): Promise<void> {
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 8000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }
}

test("a saved draft gets its own URL, shows in Your Posts, and can be deleted", async ({
  page,
  request,
}) => {
  test.setTimeout(120000);

  const session = await mintSession(request);
  if (!session) throw new Error("session mint failed — is STACKS_E2E_TEST_HELPERS on?");
  await injectSession(page, session);

  const title = `Lifecycle draft ${Date.now()}`;

  // ---- create a draft -----------------------------------------------------
  await page.goto("/blog/new");
  await skipOnboarding(page);
  await page.getByPlaceholder("Post title").fill(title);
  await page
    .getByPlaceholder("Write your post here...")
    .fill("A draft to prove the come-back-to-it loop works end to end.");
  await page.getByRole("button", { name: "Save Draft" }).click();

  // #652 — the URL is replaced with the draft's own edit path.
  await expect(page).toHaveURL(/\/blog\/[^/]+\/edit$/, { timeout: 30000 });
  const editUrl = page.url();

  // #652 — a reload reloads the SAME draft (title field still populated), i.e.
  // the draft is reload-safe, not stranded on a blank /blog/new.
  await page.reload();
  await skipOnboarding(page);
  await expect(page.getByPlaceholder("Post title")).toHaveValue(title, {
    timeout: 30000,
  });

  // #650 — the draft appears in "Your posts" with a Draft badge.
  await page.goto("/blog/mine");
  await skipOnboarding(page);
  const row = page.locator(".blog-archive__item", { hasText: title });
  await expect(row).toBeVisible({ timeout: 30000 });
  await expect(row.locator(".blog-archive__draft-badge")).toHaveText("Draft");

  // opening the row returns to the editor at the draft's own URL.
  await row.locator("a.blog-archive__link").click();
  await expect(page).toHaveURL(editUrl, { timeout: 30000 });

  // publish, so the post gets a reader view (where delete lives).
  await skipOnboarding(page);
  await page.getByRole("button", { name: "Publish" }).click();
  await page.getByRole("link", { name: "View post" }).click();
  await expect(page).toHaveURL(/\/blog\/[^/]+$/, { timeout: 30000 });

  // #651 — delete behind a confirm, then routed back to "Your posts", post gone.
  await page.getByRole("button", { name: "Delete post" }).click();
  await page.getByRole("button", { name: "Delete post" }).click();
  await expect(page).toHaveURL(/\/blog\/mine$/, { timeout: 30000 });
  await expect(
    page.locator(".blog-archive__item", { hasText: title }),
  ).toHaveCount(0);
});
