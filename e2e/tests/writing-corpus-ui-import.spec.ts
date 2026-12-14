import path from "path";
import { test, expect } from "./fixtures";
import type { Page } from "@playwright/test";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

test.beforeEach(() => {
  test.skip(
    !!process.env.SKIP_VISION,
    "Modal vision disabled to save credit (SKIP_VISION); this spec imports through the live bge-m3 embedder. Re-enable by unsetting SKIP_VISION.",
  );
});

/** Dismiss the global onboarding overlay a placement-free user gets, which
 * otherwise intercepts clicks (incl. the file-picker button). */
async function dismissOnboarding(page: Page): Promise<void> {
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }
}

/**
 * Drives the corpus IMPORT UI end to end against the live preview (#654): an
 * author opens the writing-corpus page, picks a real Markdown file through the
 * file picker, imports it, and the imported work appears in their corpus list.
 *
 * This complements writing-corpus-import.spec.ts, which exercises the import API
 * directly. Here the whole affordance is driven in the browser — Elm's
 * `File.Select.file` (the native file chooser), the base64 read, the Title
 * field, the Import button's enablement, and the works list refreshing on
 * success — so a regression in the page itself, not just the endpoint, is caught.
 *
 * Embedding is Modal (bge-m3) and scales to zero; the FIRST import after a cold
 * embedder can 500 (a tracked cold-start reliability defect, not an import
 * correctness one). So the embedder is first woken with one throwaway API import
 * (retried past a cold 503), and the UI import then lands on the warm path. A UI
 * import that still errors is retried — but only after the page reports the
 * error, never mid-flight while the button is in its disabled "Importing…" state.
 *
 * ANTI-VACUITY: the empty-corpus state is asserted BEFORE any import, so a work
 * appearing afterwards is the result of an import and not pre-existing data; and
 * the UI import is asserted by a UNIQUE title typed into the Title field, which
 * neither the warm-up import nor any other run could carry.
 */
test("the corpus page imports a picked Markdown file and shows the new work", async ({
  page,
  request,
}) => {
  test.setTimeout(300000);

  const session = await mintSession(request);
  if (!session) {
    test.skip(true, "mintSession needs STACKS_E2E_TEST_HELPERS — not this stack");
    return;
  }
  await injectSession(page, session);

  // The whole corpus surface is gated on writing_assistant consent.
  const consent = await apiCallFromPage(page, "POST", "/api/gdpr/consent", {
    consent: true,
    type: "writing_assistant",
  });
  expect(consent.status, "grant writing_assistant consent").toBe(200);

  await page.goto("/settings/writing-corpus");
  await expect(page).toHaveURL(/\/settings\/writing-corpus$/);
  await dismissOnboarding(page);

  // PRECONDITION (anti-vacuity): the import UI renders and the corpus is empty.
  await expect(
    page.getByRole("heading", { name: "Import a document" }),
  ).toBeVisible({ timeout: 30000 });
  await expect(
    page.getByText("You have not imported anything yet."),
  ).toBeVisible();

  // Wake the scale-to-zero embedder with a throwaway API import so the UI import
  // below lands on the warm path. Retried past a cold-start 503/500.
  const warmBody = {
    title: `Warm-up ${Date.now()}`,
    format: "md",
    content: Buffer.from(
      "# Warm up\n\nA short passage to wake the embedder before the UI import.",
      "utf-8",
    ).toString("base64"),
  };
  for (let attempt = 1; attempt <= 4; attempt++) {
    const res = await apiCallFromPage(page, "POST", "/api/writing/import", warmBody);
    if (res.status === 201) break;
    await page.waitForTimeout(3000);
  }

  // Reload so the page is in a clean state for the UI drive.
  await page.reload();
  await dismissOnboarding(page);
  await expect(
    page.getByRole("heading", { name: "Import a document" }),
  ).toBeVisible({ timeout: 30000 });

  // Pick a real public-domain Markdown file through the native file chooser the
  // "Choose a file" button opens (Elm's File.Select.file).
  const filePath = path.join(
    __dirname,
    "..",
    "fixtures",
    "public-domain-writing",
    "anthology.md",
  );

  const uniqueTitle = `UI corpus import ${Date.now()}`;
  const workTitle = page.locator(".wa-corpus__work-title", { hasText: uniqueTitle });
  const importError = page.getByText("That import did not go through.");

  async function pickFileAndFillTitle(): Promise<void> {
    const [chooser] = await Promise.all([
      page.waitForEvent("filechooser"),
      page.getByRole("button", { name: "Choose a file" }).click(),
    ]);
    await chooser.setFiles(filePath);

    const picked = page.locator(".wa-corpus__picked");
    await expect(picked).toBeVisible({ timeout: 15000 });
    await expect(picked.getByText("Format: MD")).toBeVisible();
    await picked.locator('input[type="text"]').fill(uniqueTitle);

    // The Import button is disabled until File.toUrl has resolved the base64 body.
    await expect(
      page.getByRole("button", { name: "Import", exact: true }),
    ).toBeEnabled({ timeout: 15000 });
  }

  // Import, settling on either the new work or the page's own error — never
  // re-clicking a mid-flight (disabled) button. Retry only after a shown error.
  let imported = false;
  for (let attempt = 1; attempt <= 2 && !imported; attempt++) {
    await pickFileAndFillTitle();
    await page.getByRole("button", { name: "Import", exact: true }).click();

    const outcome = await Promise.race([
      workTitle
        .waitFor({ state: "visible", timeout: 200000 })
        .then(() => "ok" as const)
        .catch(() => "pending" as const),
      importError
        .waitFor({ state: "visible", timeout: 200000 })
        .then(() => "error" as const)
        .catch(() => "pending" as const),
    ]);

    if (outcome === "ok") imported = true;
    // On "error" the picked file is cleared on a fresh pick next iteration; on
    // "pending" (neither within 200s) the loop ends and the assertion below fails.
  }

  expect(
    imported,
    "the picked file imported and its work appeared. If this is persistently false " +
      "on a preview whose embedder stays cold, it is a Modal reliability limit, not a " +
      "corpus-import feature gap.",
  ).toBe(true);
  await expect(workTitle).toBeVisible();
});
