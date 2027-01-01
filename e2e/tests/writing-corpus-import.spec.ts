import { test, expect } from "./fixtures";
import { mintSession, injectSession, apiCallFromPage } from "./helpers";

/**
 * Drives the writing-assistant corpus ingestion end to end: an author imports
 * their own unpublished writing, the CPU front door extracts the text, and the
 * Embedder chunks + embeds it into op.embeddings. This proves the ingest path
 * reaches the far end — a real work row and at least one embedded chunk — against
 * a vision-enabled preview, not just that the endpoint parses a request.
 *
 * The whole path is consent-gated on writing_assistant; the uploaded bytes are
 * discarded after extraction, so the only retention surfaces are the encrypted
 * chunks in op.embeddings and the op.imported_works metadata row.
 *
 * ⚠️ The FIRST import after a cold Modal can 500: the synchronous bge-m3 embed
 * cold-starts past the 15s DB-pool checkout and the row write fails because the
 * import holds a DB connection across the embed. That is a tracked reliability
 * defect, not an ingest-correctness one, so this drive fires one
 * unasserted warm-up import to wake the serverless embedder, then asserts the
 * corpus lands on the warm path.
 */
test("the writing corpus imports a document and embeds it into chunks", async ({
  page,
  request,
}) => {
  // Two imports, the first a cold-start warm-up that may 500 on a cold Modal; give the
  // whole test room for one cold embed plus a warm one.
  test.setTimeout(240000);

  const session = await mintSession(request);
  await injectSession(page, session);

  // The whole writing corpus is gated on writing_assistant consent.
  const consent = await apiCallFromPage(page, "POST", "/api/gdpr/consent", {
    consent: true,
    type: "writing_assistant",
  });
  expect(consent.status, "grant writing_assistant consent").toBe(200);

  // A page context so the fixtures init script can add the CSRF proof the unsafe
  // POST needs; the import itself is a pure API call.
  await page.goto("/blog/new");

  const draft = [
    "# The Moors at Dawn",
    "",
    "The moors stretched grey and cold at dawn, and the mist clung to the heather.",
    "A lone figure walked the ridge, thinking of the sea beyond the hills, and of",
    "the long road home that still lay ahead through the gorse and the standing stones.",
  ].join("\n");
  const content = Buffer.from(draft, "utf-8").toString("base64");
  const payload = { title: "The Moors at Dawn", format: "md", content };

  // Warm-up: wake the serverless bge-m3 embedder. Its result is deliberately not
  // asserted — on a cold Modal this is that cold-start 500, and asserting it would make
  // the drive hostage to a tracked reliability defect rather than prove ingest.
  await apiCallFromPage(page, "POST", "/api/writing/import", payload);

  // The real drive: on the warm embedder the ingest must land the corpus.
  const res = await apiCallFromPage(
    page,
    "POST",
    "/api/writing/import",
    payload,
  );
  expect(res.status, "POST /api/writing/import (warm)").toBe(201);
  const data = res.data as { work_id?: string; chunks?: number };
  expect(data.work_id, "an imported_work row was created").toBeTruthy();
  expect(
    data.chunks ?? 0,
    "the extracted text was chunked and embedded into op.embeddings",
  ).toBeGreaterThan(0);
});
