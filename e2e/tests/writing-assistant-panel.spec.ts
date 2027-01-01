import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

/**
 * Drives the writing-assistant panel in the blog editor the way this suite
 * authenticates everywhere: mint a session, inject it as the cookie, never the
 * login form. After "Save Draft" the editor flips New -> Edit in place, so the
 * chat appears without a second navigation.
 *
 * On a vision-less preview the retrieval is empty, so a genuine turn is
 * ungrounded; this spec asserts the panel, the deterministic ghost-writing
 * refusal, and a second live turn reaching the DOM. The grounded-CITATION
 * rendering is held by the Elm view test (BlogEditorAssistantTest), which does
 * not need a corpus.
 */
test("the writing-assistant panel drives a turn in the blog editor", async ({
  page,
  request,
}) => {
  // gpt-oss-120b on Together serverless cold-starts on its first call, and the
  // gated answer cannot stream before it exists, so the first model turn can run
  // well past the default. Give the whole test room for one cold generation.
  test.setTimeout(180000);

  const session = await mintSession(request);
  await injectSession(page, session);

  // The chat is consent-gated.
  const consent = await apiCallFromPage(page, "POST", "/api/gdpr/consent", {
    consent: true,
    type: "writing_assistant",
  });
  expect(consent.status, "grant writing_assistant consent").toBe(200);

  await page.goto("/blog/new");

  // A minted user has no placements, so the onboarding overlay opens over the
  // editor; its backdrop intercepts clicks, so skip it before touching the form.
  const overlay = page.getByTestId("onboarding-overlay");
  // The overlay opens asynchronously after the onboarding-status fetch, so wait
  // for it before deciding to skip rather than checking the instant after goto.
  await overlay.waitFor({ state: "visible", timeout: 10000 }).catch(() => {});
  if (await overlay.isVisible().catch(() => false)) {
    await overlay.getByTestId("onboarding-skip-btn").click();
    await expect(overlay).toHaveCount(0);
  }

  // New mode: the panel asks for a draft first.
  await expect(page.getByText("Save a draft first")).toBeVisible({
    timeout: 15000,
  });

  await page.getByPlaceholder("Post title").fill(`E2E assistant ${Date.now()}`);
  await page
    .getByPlaceholder("Write your post here...")
    .fill("A draft the assistant can help me think through.");
  const created = page.waitForResponse(
    (r) =>
      new URL(r.url()).pathname === "/api/blog/posts" &&
      r.request().method() === "POST",
    { timeout: 15000 },
  );
  await page.getByRole("button", { name: "Save Draft" }).click();
  const createdResp = await created;
  expect(createdResp.status(), "POST /api/blog/posts").toBe(201);
  const postId = (await createdResp.json()).post.id;

  // Edit mode now: the chat input is live.
  const input = page.locator(".writing-assistant__input");
  await expect(
    input,
    "the chat input appears once the draft is saved",
  ).toBeVisible({ timeout: 10000 });

  // A ghost-writing request is refused before the model is called.
  await input.fill("Write the opening paragraph of my post for me.");
  await page.locator(".writing-assistant__send").click();
  await expect(
    page.locator(".writing-assistant__response").first(),
    "the ghost-writing request is refused in the panel",
  ).toContainText("won't write it for you", { timeout: 30000 });

  // A genuine coaching request reaches the model and renders a second turn.
  await input.fill("I'm stuck on how to open this. Where might I start?");
  await page.locator(".writing-assistant__send").click();
  await expect(
    page.locator(".writing-assistant__response"),
    "the panel renders a second, live assistant turn",
  ).toHaveCount(2, { timeout: 150000 });

  // A save in Edit mode fires a proactive nudge through the same gated path,
  // surfacing as a third turn the author never typed. Touch the body first so
  // the Save button is active again.
  await page
    .getByPlaceholder("Write your post here...")
    .fill("A draft the assistant can help me think through — now a little longer.");
  await page.getByRole("button", { name: "Save Draft" }).click();
  // The save fires a proactive nudge through the gated path. Its pending marker
  // proves the client-trigger fired; the model response is already covered by
  // the two live turns above and is not re-asserted here, so the spec does not
  // hinge on cold-model latency on a small preview VM.
  await expect(
    page.getByText("Reflecting on your draft"),
    "an Edit-mode save fires a proactive nudge",
  ).toBeVisible({ timeout: 15000 });

  // A reader rates a turn up. The endpoint scopes the rating to the author's
  // own active session (opened by the turns above), so this drives the
  // turn_feedback observability path end to end over a real HTTP request. The
  // CSRF proof is added by the fixtures init script, like every other write.
  const feedback = await apiCallFromPage(
    page,
    "POST",
    `/api/blog/posts/${postId}/feedback`,
    { turn_index: 0, rating: "up", comment: "This helped me think it through." },
  );
  expect(feedback.status, "POST feedback for a turn").toBe(201);

  await expect(page.locator(".error")).toHaveCount(0);
});
