import { test, expect } from "./fixtures";
import type { APIRequestContext, Page } from "@playwright/test";
import { mintOrSkip, injectSession, apiCallFromPage, uniqueEmail } from "./helpers";

/**
 * Reciprocal block filtering on a blog post's comment thread (#656).
 *
 * `Blog.list_comments/2` hides a comment when `op.blocked_pair(viewer, author)`
 * is true — a block in EITHER direction, not only the one the viewer themselves
 * made. So a block A→B must hide B's comments from A (the forward direction A
 * can see from their own `op.user_blocks` row) AND hide A's comments from B (the
 * reverse direction B's own RLS scope cannot see). This drives both directions
 * end to end, live, against the preview.
 *
 * WHY A THIRD AUTHOR. A reciprocal block also hides each user's POSTS from the
 * other (`Visibility.can_view?` resolves the block against the post's owner), so
 * if A or B authored the post, the block would make the post itself unreachable
 * to the other. The post is authored by a third user C, whom neither blocks, so
 * it stays visible to both — isolating the COMMENT filter from the post filter.
 *
 * ⚠️ WHY THE THREAD IS READ THROUGH THE AUTHENTICATED ENDPOINT, NOT THE RENDERED
 * DOM. On this branch the SPA cannot render ANY comment thread: `commentDecoder`
 * (Types/BlogPost.elm) decodes camelCase keys (`postId`/`authorId`/`parentId`/
 * `createdAt`) while the API serves snake_case (`post_id`/`author_id`/…), so the
 * decode fails and the page shows "Could not load comments." for every post. The
 * frontend unit test (BlogPostCommentTest.elm) feeds the decoder camelCase JSON,
 * so it never caught the live shape. That is a real, pre-existing UI bug, tracked
 * separately and OUT OF SCOPE here — it is not the block feature. The reciprocal
 * FILTERING under test is the server's `list_comments/2`, reached at
 * `GET /api/posts/:id/comments`; this spec drives that endpoint from each user's
 * real authenticated browser session (the HttpOnly session cookie injected by
 * `injectSession`, carried by the in-page fetch), which exercises the exact auth
 * path and query the SPA would — everything but the broken decoder.
 *
 * No model is involved. Needs the `STACKS_E2E_TEST_HELPERS` session-mint endpoint
 * (mintOrSkip skips cleanly when off).
 *
 * ANTI-VACUITY: before the block, the thread is asserted to carry BOTH comments
 * for BOTH viewers, so the later absence checks are on a thread that demonstrably
 * held the comment first; and each post-block check asserts the viewer's OWN
 * comment is still present, proving the query ran and returned rows before
 * asserting the other comment is gone.
 */

async function createPublishedPlatformPost(
  request: APIRequestContext,
  authorToken: string,
  title: string,
): Promise<string> {
  const create = await request.post("/api/blog/posts", {
    headers: { Authorization: `Bearer ${authorToken}` },
    data: {
      title,
      body: "A quiet corner of the platform where anyone signed in may comment.",
      visibility: "platform",
    },
  });
  expect(create.ok(), `create post: HTTP ${create.status()}`).toBeTruthy();
  const postId = (await create.json()).post.id as string;

  const publish = await request.post(`/api/blog/posts/${postId}/publish`, {
    headers: { Authorization: `Bearer ${authorToken}` },
  });
  expect(publish.ok(), `publish post: HTTP ${publish.status()}`).toBeTruthy();
  return postId;
}

async function postComment(
  request: APIRequestContext,
  token: string,
  postId: string,
  body: string,
): Promise<void> {
  const resp = await request.post(`/api/posts/${postId}/comments`, {
    headers: { Authorization: `Bearer ${token}` },
    data: { body },
  });
  expect(resp.status(), `post comment "${body}": HTTP ${resp.status()}`).toBe(201);
}

/** The comment bodies this signed-in browser session sees for the post — read
 * through the same authenticated endpoint the SPA uses (minus its broken decoder). */
async function visibleCommentBodies(page: Page, postId: string): Promise<string[]> {
  const res = await apiCallFromPage(page, "GET", `/api/posts/${postId}/comments`);
  expect(res.status, "GET comments as the signed-in viewer").toBe(200);
  const data = res.data as { comments: Array<{ body: string }> };
  return data.comments.map((c) => c.body);
}

test("a block hides the blocked author's comment reciprocally — in both directions", async ({
  page,
  request,
}) => {
  test.setTimeout(120000);

  const rand = Math.floor(Math.random() * 1_000_000);

  const author = await mintOrSkip(request, {
    email: uniqueEmail("e2e-cmt-author"),
    displayName: `Thread Host ${rand}`,
  });
  const blocker = await mintOrSkip(request, {
    email: uniqueEmail("e2e-cmt-blocker"),
    displayName: `Blocker A ${rand}`,
  });
  const blocked = await mintOrSkip(request, {
    email: uniqueEmail("e2e-cmt-blocked"),
    displayName: `Blocked B ${rand}`,
  });

  // A platform post needs its author's profile ceiling at platform.
  const loosen = await request.put("/api/settings/profile_visibility", {
    headers: { Authorization: `Bearer ${author.token}` },
    data: { profile_visibility: "platform" },
  });
  expect(loosen.ok(), `loosen author profile: HTTP ${loosen.status()}`).toBeTruthy();

  const postId = await createPublishedPlatformPost(
    request,
    author.token,
    `Reciprocal block thread ${rand}`,
  );

  // Two distinctive top-level comments, one from each of A and B.
  const bodyA = `Marginalia from the blocker, A-${rand}`;
  const bodyB = `Marginalia from the blocked, B-${rand}`;
  await postComment(request, blocker.token, postId, bodyA);
  await postComment(request, blocked.token, postId, bodyB);

  const postUrl = `/blog/${postId}`;

  // PRECONDITION (anti-vacuity): both comments are in the thread for BOTH viewers.
  await injectSession(page, blocked);
  await page.goto(postUrl);
  await expect(page.locator(".blog-post__title")).toBeVisible({ timeout: 15000 });
  expect(await visibleCommentBodies(page, postId)).toEqual(
    expect.arrayContaining([bodyA, bodyB]),
  );

  await injectSession(page, blocker);
  await page.goto(postUrl);
  expect(await visibleCommentBodies(page, postId)).toEqual(
    expect.arrayContaining([bodyA, bodyB]),
  );

  // A blocks B.
  const block = await request.post(`/api/users/${blocked.userId}/block`, {
    headers: { Authorization: `Bearer ${blocker.token}` },
  });
  expect(block.status(), `A blocks B: HTTP ${block.status()}`).toBe(200);

  // FORWARD: A (the blocker) no longer sees B's comment; A's own still shows.
  await injectSession(page, blocker);
  await page.goto(postUrl);
  const asBlocker = await visibleCommentBodies(page, postId);
  expect(asBlocker, "A still sees A's own comment").toContain(bodyA);
  expect(asBlocker, "A no longer sees B's comment").not.toContain(bodyB);

  // REVERSE (reciprocal): B never blocked anyone, yet A's comment is now hidden
  // from B; B's own still shows. The half a one-directional block list cannot do.
  await injectSession(page, blocked);
  await page.goto(postUrl);
  const asBlocked = await visibleCommentBodies(page, postId);
  expect(asBlocked, "B still sees B's own comment").toContain(bodyB);
  expect(asBlocked, "B no longer sees A's comment (reciprocal)").not.toContain(bodyA);
});
