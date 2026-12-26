import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

test.beforeEach(() => {
  test.skip(
    !!process.env.SKIP_VISION,
    "Modal vision disabled to save credit (SKIP_VISION); this spec drives a live dialogue model. Re-enable by unsetting SKIP_VISION."
  );
});

/**
 * Proves the assistant READS THE AUTHOR'S DRAFT — the property the dialogue spec
 * next door does NOT check, and the one that was broken in production.
 *
 * The failure this guards against: the interactive chat turn was wired to pass
 * only the typed prompt, never the draft. Retrieval embedded the prompt, found
 * nothing in a fresh corpus, fell through to the public web arm keyed on the raw
 * prompt string, and the model parroted whatever matched — "middle grade / Love
 * Overcoming Adversity", and literally a Reddit "whatsthatbook" post. Every one
 * of those answers is non-empty and is not the error fallback, so the dialogue
 * spec stayed green while the feature was blind.
 *
 * So this test asks a question that is ONLY answerable from the draft — "which
 * two books am I linking?" — and asserts the reply names them. A draft-blind
 * pipeline cannot produce "Federici" or "Caliban"; a draft-grounded one reads
 * them straight back. That single token is the difference between fixed and
 * broken, so the assertion cannot pass vacuously.
 *
 * Live-stack spec: the answer comes from the Modal-served dialogue model (cold
 * start on first hit), same as writing-assistant-dialogue.spec.ts.
 */
test("the assistant answers from the draft, naming the books the draft names", async ({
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
  // editor; dismiss it before touching the form (it opens asynchronously).
  const overlay = page.getByTestId("onboarding-overlay");
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }

  // The exact scenario a real author hit: a draft that names its two books in
  // the opening line, and a question that can only be answered by reading it.
  await page.getByPlaceholder("Post title").fill(`Debt and communism ${Date.now()}`);
  await page
    .getByPlaceholder("Write your post here...")
    .fill(
      "Debt by David Graeber and Silvia Federici's Caliban and the Witch feel " +
        "like they were written to be read together.",
    );
  await page.getByRole("button", { name: "Save Draft" }).click();

  const input = page.locator(".writing-assistant__input");
  await expect(input).toBeVisible({ timeout: 30000 });

  await input.fill("Can you tell which two books I'm trying to link?");
  await page.locator(".writing-assistant__send").click();

  const response = page.locator(".writing-assistant__response").first();
  // Generous: the Modal dialogue scales to zero, so the first turn pays a cold start.
  await expect(response).toBeVisible({ timeout: 320000 });
  await expect(response).not.toContainText("I couldn't answer that just now");

  const answer = (await response.innerText()).trim();
  expect(answer.length, "a real, non-trivial answer").toBeGreaterThan(10);

  // THE DRAFT-GROUNDING ASSERTION. These tokens appear only in the draft; a
  // pipeline that never saw the draft (the production bug) cannot emit them.
  expect(
    answer,
    "the answer must name a book/author from the draft, proving it was read",
  ).toMatch(/caliban|federici|graeber/i);
});
