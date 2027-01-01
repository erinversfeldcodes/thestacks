import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

/**
 * Verifies two of the writing-assistant MANAGEMENT surfaces are wired, reachable,
 * and render the correct state — the half that was only compile-checked when the
 * pages were built:
 *
 *   - /settings/writing-assistant — the author's session list
 *   - /settings/writing-corpus — import + per-chunk annotation, consent-gated
 *
 * (The third authoring surface, Your Posts / Blog.Mine, is covered by
 * author-content-lifecycle.spec.ts.)
 *
 * The data-flow underneath (list/delete a session; import + annotate a chunk) is
 * covered by backend tests (sessions_test 4/0; corpus_test 7/0 incl. the
 * idempotency mutation-test) and, for import, the API-level
 * writing-corpus-import.spec. This spec proves the NEW UIs themselves render and
 * are reachable. Auth is a minted `.test` session (no real login).
 */

test("the writing-assistant session page is reachable and shows its empty state", async ({
  page,
  request,
}) => {
  test.setTimeout(60000);

  const session = await mintSession(request);
  if (!session) throw new Error("session mint failed — is STACKS_E2E_TEST_HELPERS on?");
  await injectSession(page, session);

  await page.goto("/settings/writing-assistant");
  await expect(page).toHaveURL(/\/settings\/writing-assistant$/);
  await expect(
    page.getByText("You have no writing-assistant sessions yet."),
  ).toBeVisible({ timeout: 30000 });
});

test("the writing-corpus page gates on consent, then shows the import + empty corpus", async ({
  page,
  request,
}) => {
  test.setTimeout(60000);

  const session = await mintSession(request);
  if (!session) throw new Error("session mint failed — is STACKS_E2E_TEST_HELPERS on?");
  await injectSession(page, session);

  // A fresh user has NO writing_assistant consent → the page shows the consent
  // prompt (and the endpoints would 403), not the corpus UI.
  await page.goto("/settings/writing-corpus");
  await expect(page).toHaveURL(/\/settings\/writing-corpus$/);
  await expect(page.getByText("enable the writing assistant")).toBeVisible({
    timeout: 30000,
  });

  // Grant consent and reload → the corpus UI (import affordance + empty works)
  // renders in place of the prompt.
  const consent = await apiCallFromPage(page, "POST", "/api/gdpr/consent", {
    consent: true,
    type: "writing_assistant",
  });
  expect(consent.status, "grant writing_assistant consent").toBe(200);

  await page.reload();
  await expect(
    page.getByRole("heading", { name: "Import a document" }),
  ).toBeVisible({ timeout: 30000 });
  await expect(
    page.getByText("You have not imported anything yet."),
  ).toBeVisible();
});
