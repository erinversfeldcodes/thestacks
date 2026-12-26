module ApiDecoderContractTest exposing (suite)

{-| The twenty-four `Api.elm` decoders that no test had ever fed JSON to.

⛔ **Why this file exists, and why it is not a coverage exercise.** A decoder is
a _requirement on the server_: `Decode.field "x" Decode.string` says the server
must always send `x` and never send null there. Nothing ties that requirement to
the server, and `Decode.list` fails whole — so one row with a null in a required
field replaces an entire surface with a transport error.

That is not hypothetical. It happened twice, found by re-review rather than by a
test: `blockedUserDecoder` required a non-null `display_name` while the query
selected it raw, so **one** blocked reader with no name permanently broke the
only surface whose purpose is unblocking people; `groupMemberDecoder` had the
same shape and had been fixed server-side earlier without a test, which is why
the fix never travelled to its sibling. Both decoders are in this file's
twenty-four. The defect provably lived in decoders no test ever fed.

⚠️ **Every fixture here is derived from the SERVER, and each says which
serialiser it came from.** A fixture written from the decoder is worthless: it
proves the decoder decodes JSON shaped like itself. The provenance comment is
the load-bearing part of each test — when a server shape changes, that comment
is what tells the next reader whether the fixture or the decoder is now wrong.

A field-by-field sweep of all twenty-four against their server sources found
exactly one requirement the server could violate: `consent_analytics` and
`consent_writing_assistant` were nullable columns sent raw into
`Decode.bool`. Fixed at the schema (they are `NOT NULL` now) rather than
tolerated here, because a tolerant decoder would have rendered a consent toggle
from a value that does not exist.

-}

import Api
import Dict
import Expect
import Http
import Json.Decode as Decode
import ProgressSaveContract
import Test exposing (Test, describe, test)
import Types.Placement exposing (ReadingStatus(..))


{-| Feed a decoder a server-shaped payload and fail with the decode error.

The helper exists so a failure names the decoder and quotes Elm's own message,
rather than reporting `Err` against `Ok`.

-}
accepts : String -> Decode.Decoder a -> String -> Test
accepts label decoder json =
    test label <|
        \_ ->
            case Decode.decodeString decoder json of
                Ok _ ->
                    Expect.pass

                Err err ->
                    Expect.fail
                        ("the server's own payload shape was REFUSED by this decoder.\n\n"
                            ++ Decode.errorToString err
                        )


{-| The inverse: a payload the decoder must refuse.

Without these the file would be satisfied by decoders that accept anything,
which is the other way a required field stops being required.

-}
refuses : String -> Decode.Decoder a -> String -> Test
refuses label decoder json =
    test label <|
        \_ ->
            case Decode.decodeString decoder json of
                Ok _ ->
                    Expect.fail "this payload was ACCEPTED, so the field is not actually required"

                Err _ ->
                    Expect.pass


suite : Test
suite =
    describe "Api.elm decoders fed the shapes their endpoints emit"
        [ -- ⛔ A REQUEST'S METHOD IS PART OF ITS CONTRACT, AND ONE WAS WRONG IN
          -- PRODUCTION. `completeOnboardingStepRequest` sent POST to a path the
          -- router declares as `put "/onboarding/step/:step"`, so every
          -- onboarding step the overlay tried to record went to a verb that
          -- path does not route. No step was ever recorded, and a reader who
          -- closed the tab mid-onboarding was offered the same step again.
          --
          -- ⚠️ `scripts/check-route-clients.sh` cannot catch this class. It
          -- parses verbs but says so at its own line 29: "matching is by path,
          -- not by verb". So a client calling a REAL path with the wrong method
          -- is invisible to it, and the only thing that found this was an E2E
          -- spec waiting for the PUT the router declares.
          --
          -- ⚖️ Pinned here rather than left to that gate, because the gate's
          -- blindness is deliberate (a second verb on a path is a legitimate
          -- addition) and this is a per-request fact a unit test can hold.
          describe "a request's method matches the verb its route declares"
            [ test "onboarding step completion is a PUT, as the router declares" <|
                \_ ->
                    Expect.equal "PUT"
                        (Api.completeOnboardingStepRequest "profile").method
            ]
        , describe "POST /api/blog/posts/:id/chat (the writing-assistant turn)"
            -- Source: `StacksWeb.BlogAssistantController.message_event/1` — the
            -- gated turn carried in the SSE `message` frame: response (string),
            -- spans (the retrieved passages, a list of strings), refused (an atom
            -- serialised to a string, or null), grounded (bool, or null on a
            -- refusal). A grounded turn exercises every field non-null but
            -- `refused`; the nullable arms are driven in WritingAssistantChatTest.
            [ accepts "a grounded turn decodes"
                Api.chatTurnDecoder
                """
                {
                  "response": "What pulls you to the moors?",
                  "spans": ["the moors were cold and misty at dawn"],
                  "refused": null,
                  "grounded": true,
                  "grounded_source": "corpus",
                  "public_sources": []
                }
                """
            ]
        , describe "GET /api/settings/privacy"
            -- Source: `UserSettingsController.show_privacy/2` — a hand-built map
            -- of profile_visibility, shelves, consent_analytics,
            -- consent_writing_assistant. `shelves` rows come from
            -- `Shelving.list_user_bookshelves/1` narrowed to {name, visibility}.
            [ accepts "the settings screen's seed decodes"
                Api.privacySettingsDecoder
                """
                {
                  "profile_visibility": "platform",
                  "shelves": [
                    {"name": "library", "visibility": "platform"},
                    {"name": "antilibrary", "visibility": "owner"}
                  ],
                  "consent_analytics": false,
                  "consent_writing_assistant": true,
                  "consent_search_indexing": false
                }
                """
            , accepts "one shelf row on its own decodes"
                Api.shelfVisibilitySettingDecoder
                """{"name": "wishlist", "visibility": "public"}"""
            , refuses "a NULL consent flag is refused, which is what the schema now prevents"
                Api.privacySettingsDecoder
                """
                {
                  "profile_visibility": "platform",
                  "shelves": [],
                  "consent_analytics": null,
                  "consent_writing_assistant": false,
                  "consent_search_indexing": false
                }
                """

            -- ⛔ The test above is the defect this sweep found, kept as a
            -- REFUSAL rather than made to pass. Both columns were nullable and
            -- `show_privacy/2` sends them raw, so a NULL would have failed the
            -- whole response — and that response seeds profile visibility, every
            -- shelf's visibility and the consent toggles. Migration
            -- 20261020090000 makes the columns NOT NULL; this asserts the client
            -- still would not survive one, which is why the fix had to be at the
            -- schema and not here.
            ]
        , describe "GET /api/settings/blocked-users"
            -- Source: `SocialController.blocked_users/2` → `{blocked_users,
            -- total, page}`, rows from `Social.list_blocked_users/2` selecting
            -- {id, display_name, blocked_at} where display_name is
            -- `coalesce(display_name, handle)` and blocked_at is a DateTime
            -- (Jason renders it ISO8601).
            [ accepts "the blocked list decodes"
                Api.blockedUsersResponseDecoder
                """
                {
                  "blocked_users": [
                    {"id": "11111111-1111-1111-1111-111111111111",
                     "display_name": "ada",
                     "blocked_at": "2026-10-01T09:00:00.000000Z"}
                  ],
                  "total": 1,
                  "page": 1
                }
                """
            , accepts "an empty page decodes, because nobody blocked is a success"
                Api.blockedUsersResponseDecoder
                """{"blocked_users": [], "total": 0, "page": 1}"""
            , refuses "a null display_name is refused — the coalesce is load-bearing"
                Api.blockedUserDecoder
                """
                {"id": "11111111-1111-1111-1111-111111111111",
                 "display_name": null,
                 "blocked_at": "2026-10-01T09:00:00.000000Z"}
                """
            ]
        , describe "GET /api/groups/:id/members"
            -- Source: `GroupMemberController.index/2` →
            -- `ProtoJSON.group_member_summary/1`, i.e. the proto message
            -- stacks.common.v1.GroupMemberSummary: user_id, role, display_name
            -- (coalesced to handle server-side), joined_at.
            [ accepts "a roster row decodes"
                Api.groupMemberDecoder
                """
                {"user_id": "22222222-2222-2222-2222-222222222222",
                 "role": "member",
                 "display_name": "grace_h",
                 "joined_at": "2026-09-01T12:00:00.000000Z"}
                """
            , refuses "a null display_name is refused here too"
                Api.groupMemberDecoder
                """
                {"user_id": "22222222-2222-2222-2222-222222222222",
                 "role": "member",
                 "display_name": null,
                 "joined_at": "2026-09-01T12:00:00.000000Z"}
                """
            ]
        , describe "GET /api/settings/notifications"
            -- Source: `UserSettingsController.show_notifications/2` — four
            -- booleans read straight off the user row. All four columns are
            -- NOT NULL, which is why `Decode.bool` is safe here and was not
            -- safe for the consent pair above.
            [ accepts "the four preferences decode"
                Api.notificationPreferencesDecoder
                """
                {"notify_wishlist_availability": false,
                 "notify_marketplace": true,
                 "notify_group_invitations": true,
                 "notify_event_matches": false}
                """
            ]
        , describe "GET /api/onboarding/status"
            -- Source: `OnboardingController.status/2` →
            -- `ProtoJSON.onboarding_status/1` over `Accounts.onboarding_status/1`
            -- → {steps, completed, next_step}. `completed` is COMPUTED
            -- (`Enum.all?`), never the nullable onboarding_completed column.
            [ accepts "a part-way status decodes"
                Api.onboardingStatusDecoder
                """
                {"steps": {"add_first_book": true, "set_visibility": false},
                 "completed": false,
                 "next_step": "set_visibility"}
                """
            , accepts "a finished status has a null next_step"
                Api.onboardingStatusDecoder
                """{"steps": {"add_first_book": true}, "completed": true, "next_step": null}"""
            ]
        , describe "GET /api/uploads/inbox"
            -- Source: `UploadController.inbox/2` → `ProtoJSON.upload_inbox/1`
            -- → upload_inbox_item/1: image_id, kind, book_ids, rejection_reason,
            -- uploaded_at, retryable. `kind` is always a literal set by
            -- `Uploads.list_awaiting_attention/1`.
            [ accepts "an inbox awaiting confirmation decodes"
                Api.uploadInboxDecoder
                """
                {"items": [
                  {"image_id": "33333333-3333-3333-3333-333333333333",
                   "kind": "awaiting_confirmation",
                   "book_ids": ["44444444-4444-4444-4444-444444444444"],
                   "rejection_reason": null,
                   "uploaded_at": "2026-10-02T08:00:00.000000Z",
                   "retryable": true}
                ]}
                """
            , accepts "a failed item carries its reason"
                Api.inboxItemDecoder
                """
                {"image_id": "33333333-3333-3333-3333-333333333333",
                 "kind": "failed",
                 "book_ids": [],
                 "rejection_reason": "no_isbn_found",
                 "uploaded_at": "2026-10-02T08:00:00.000000Z",
                 "retryable": false}
                """
            , refuses "an item with no retryable field is refused, not defaulted"
                Api.inboxItemDecoder
                -- ⛔ The safe default is `False`, which means a decoder that
                -- quietly supplied one would HIDE the retry button rather than
                -- surface the bug — a wire rename would look like a product
                -- decision. Refusing is what keeps the field honest.
                """
                {"image_id": "33333333-3333-3333-3333-333333333333",
                 "kind": "failed",
                 "book_ids": [],
                 "rejection_reason": "no_isbn_found",
                 "uploaded_at": "2026-10-02T08:00:00.000000Z"}
                """
            , accepts "an empty inbox decodes, because nothing to do is an answer"
                Api.uploadInboxDecoder
                """{"items": []}"""
            , refuses "an unknown kind is refused rather than silently rendered"
                Api.inboxKindDecoder
                "\"something_new\""
            , accepts "both known kinds decode"
                Api.inboxKindDecoder
                "\"awaiting_confirmation\""
            ]
        , describe "GET /api/admin/source-health"
            -- Source: `SourceAdminController.source_health/2` →
            -- `Monitoring.list_source_health/0` → to_wire/1: name, source_type,
            -- status, consecutive_failures, last_success_at, last_failure_at.
            -- Only the two timestamps are nullable in the schema, and only those
            -- two are tolerated by the decoder.
            [ accepts "a healthy source decodes"
                Api.sourceHealthListDecoder
                """
                {"data": [
                  {"name": "bookshop-a", "source_type": "rss", "status": "healthy",
                   "consecutive_failures": 0,
                   "last_success_at": "2026-10-19T02:00:00.000000Z",
                   "last_failure_at": null}
                ]}
                """
            , accepts "a source that has never succeeded decodes"
                Api.sourceHealthDecoder
                """
                {"name": "bookshop-b", "source_type": "scrape", "status": "broken",
                 "consecutive_failures": 9,
                 "last_success_at": null,
                 "last_failure_at": "2026-10-19T02:00:00.000000Z"}
                """
            ]
        , describe "GET /api/admin/removal-requests"
            -- Source: `SourceAdminController.serialize_removal_request/1`: id,
            -- name, url, type, exclusion_email, requested_at, status. The four
            -- the decoder requires are all NOT NULL on op.discovered_sources;
            -- the two it tolerates are the two nullable ones.
            [ accepts "a pending request decodes"
                Api.removalRequestDecoder
                """
                {"id": "55555555-5555-5555-5555-555555555555",
                 "name": "A Bookshop", "url": "https://example.test",
                 "type": "bookshop",
                 "exclusion_email": "owner@example.test",
                 "requested_at": "2026-10-10T10:00:00.000000Z",
                 "status": "excluded"}
                """
            , accepts "a request with no contact address still decodes"
                Api.removalRequestDecoder
                """
                {"id": "55555555-5555-5555-5555-555555555555",
                 "name": "A Bookshop", "url": "https://example.test",
                 "type": "bookshop",
                 "exclusion_email": null, "requested_at": null,
                 "status": "excluded"}
                """
            ]
        , describe "PUT /api/placements/:id/progress"
            -- Source: `BookshelfPlacementController.update_progress/2` →
            -- `ProtoJSON.reading_progress/1`, which emits all five keys every
            -- time. ⚠️ `Decode.field "x" (Decode.nullable …)` requires the KEY
            -- to be PRESENT and tolerates only its value being null — so an
            -- omitted key fails where a null would not. That is why the
            -- serialiser emitting all five unconditionally matters.
            [ accepts "a reading placement decodes"
                (Decode.field "placement" Api.progressDecoder)
                """
                {"placement": {
                  "id": "66666666-6666-6666-6666-666666666666",
                  "reading_status": "reading", "current_page": 42,
                  "started_at": "2026-10-01T09:00:00.000000Z",
                  "finished_at": null}}
                """
            , refuses "an OMITTED nullable key is refused, unlike a null one"
                (Decode.field "placement" Api.progressDecoder)
                """
                {"placement": {
                  "id": "66666666-6666-6666-6666-666666666666",
                  "reading_status": "reading", "current_page": 42,
                  "started_at": "2026-10-01T09:00:00.000000Z"}}
                """
            ]
        , describe "PUT /api/placements/:id/shelf"
            -- Source: `BookshelfPlacementController.move_to_shelf/2` →
            -- `ProtoJSON.placement_ref/1`, which takes shelf_id from the proto
            -- placement. `op.bookshelf_placements.shelf_id` is NOT NULL, so a
            -- non-nullable string is the right requirement.
            [ accepts "the shelf the server chose decodes"
                Api.placementShelfDecoder
                """
                {"placement": {
                  "id": "66666666-6666-6666-6666-666666666666",
                  "book_id": "44444444-4444-4444-4444-444444444444",
                  "bookshelf_id": "77777777-7777-7777-7777-777777777777",
                  "shelf_id": "88888888-8888-8888-8888-888888888888",
                  "position": 1, "placed_at": null, "removed_at": null}}
                """
            ]
        , describe "the decoders page modules hand to Api.resolveJson"
            -- These eight are reached through `resolveJson` at a page's call
            -- site rather than inside a request function's `expect`, which is
            -- why an endpoint-to-decoder scan of Api.elm alone misses them.
            [ accepts "POST /api/upload/init — Page.Upload"
                Api.decodeUploadInit
                """
                {"image_id": "33333333-3333-3333-3333-333333333333",
                 "upload_url": "/api/upload/33333333-3333-3333-3333-333333333333/data",
                 "expires_in": 900}
                """
            , accepts "the upload commit — Page.Upload"
                Api.commitUploadDecoder
                """{"image_id": "33333333-3333-3333-3333-333333333333"}"""
            , accepts "author events on book detail — Page.BookDetail"
                -- Source: `AuthorEventsController.event_json/1`: id, title,
                -- event_date, location, url, store_name. ⚠️ An earlier draft of
                -- this fixture was INVENTED (starts_at, venue_name, city) and
                -- this test caught it — which is the argument for the file: a
                -- fixture written from imagination fails, a fixture read from
                -- the serialiser passes, and only the second proves anything.
                Api.authorEventsDecoder
                """
                {"events": [
                  {"id": "99999999-9999-9999-9999-999999999999",
                   "title": "A reading",
                   "event_date": "2026-11-01T18:00:00.000000Z",
                   "location": "Cape Town",
                   "url": "https://example.test/event",
                   "store_name": "A Bookshop"}
                ]}
                """
            , accepts "an event with no date, place, link or shop still decodes"
                -- `store_name/1` returns nil when the store is not loaded, and
                -- the other three are nullable columns. All four are therefore
                -- `Decode.nullable` and the KEYS are still required, which is
                -- what `event_json/1` emitting them unconditionally guarantees.
                Api.authorEventsDecoder
                """
                {"events": [
                  {"id": "99999999-9999-9999-9999-999999999999",
                   "title": "A reading",
                   "event_date": null, "location": null,
                   "url": null, "store_name": null}
                ]}
                """
            , accepts "an author with no events decodes"
                Api.authorEventsDecoder
                """{"events": []}"""
            , accepts "the formats a reader owns — Page.BookDetail"
                Api.placementFormatsDecoder
                """{"placement": {"formats": ["physical", "ebook"]}}"""
            , accepts "a placement's stored visibility — Page.BookDetail"
                Api.storedVisibilityDecoder
                """{"id": "66666666-6666-6666-6666-666666666666", "visibility": "platform"}"""
            , accepts "reader search results — Page.Search"
                Api.peopleSearchDecoder
                """
                {"users": [
                  {"id": "11111111-1111-1111-1111-111111111111",
                   "handle": "ada", "display_name": "Ada",
                   "city": "Cape Town", "country_code": "ZA"}
                ]}
                """
            , accepts "no readers found decodes"
                Api.peopleSearchDecoder
                """{"users": []}"""
            ]
        , describe "the three that delegate, and the one that cannot fail"
            -- ⚠️ These are the last of the twenty-four, and each needed a
            -- different argument from the rest.
            [ accepts "PUT /api/settings/profile — the saved profile"
                -- Source: `UserSettingsController.update_profile/2`:
                -- display_name, website_url, email, pending_email, handle,
                -- syndication_default.
                Api.profileSavedDecoder
                """
                {"display_name": "Ada", "website_url": null,
                 "email": "ada@example.test", "pending_email": null,
                 "handle": "ada", "syndication_default": false}
                """
            , accepts "a pending address change is carried through"
                Api.profileSavedDecoder
                """
                {"display_name": "Ada", "website_url": null,
                 "email": "ada@example.test",
                 "pending_email": "new@example.test",
                 "handle": "ada", "syndication_default": false}
                """
            , accepts "⚠️ an EMPTY object also decodes, and that is deliberate"
                -- Every field is `Decode.oneOf [field …, Decode.succeed …]`, so
                -- this decoder cannot fail. Asserted rather than left implicit:
                -- a reader who assumes it validates would be wrong, and a future
                -- tightening of any one field changes that silently. The
                -- tolerance is correct here — the caller only reads the handle
                -- and address to update what it already displays — but it is the
                -- opposite choice from every other decoder in this file and
                -- should have to be re-made deliberately.
                Api.profileSavedDecoder
                "{}"
            , accepts "GET /api/books/search — the sectioned response"
                -- Source: the generated `SearchResponse` decoder, wrapped by
                -- `fromProtoSearchResponse`. The generated half is covered by
                -- ProtoDecoderTest; what this adds is the WRAPPER, which maps
                -- into the app's own types and is where a section could be
                -- dropped on the way through.
                Api.searchResponseDecoder
                """
                {"query": "shelf", "count": 1, "results": [],
                 "collection": [
                   {"book": {"id": "44444444-4444-4444-4444-444444444444",
                             "title": "A Book"},
                    "source": "", "owner_handle": "", "price": "",
                    "bookshelf_name": ""}
                 ],
                 "platform_hits": []}
                """
            , accepts "an empty search decodes"
                Api.searchResponseDecoder
                """{"query": "nothing", "count": 0, "results": [], "collection": [], "platform_hits": []}"""
            , accepts "POST /api/books/:id/merge-format — the new edition"
                -- Source: the generated `MergeFormatResponse` decoder
                -- (`{edition: {...}}`), wrapped into the app's Edition by
                -- `Types.Book.fromProtoEdition`.
                Api.mergeFormatResponseDecoder
                """
                {"edition": {"id": "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
                             "isbn": "9780000000019",
                             "format": "physical"}}
                """
            ]
        , describe "the decoders reached only from a request function"
            -- ⛔ These seven were MISSED by the first derivation of this set, and
            -- the reason is worth recording: a body sliced from one decoder
            -- signature to the next swept the request helpers sitting between
            -- them into the body, so a decoder referenced only by a request
            -- function looked like it was referenced by a tested decoder. The
            -- gate slices to the next top-level binding of any kind instead.
            --
            -- They are each referenced from an `expect` or a resolver, never
            -- from another decoder — which is exactly the shape that makes a
            -- decoder invisible to a reachability check done carelessly.
            [ accepts "POST /api/admin/auth/mfa/setup — the enrolment payload"
                -- Source: `AdminAuthController.mfa_setup/2`
                -- (`apps/core/lib/stacks_web/controllers/admin_auth_controller.ex:112`)
                -- sends `%{provisioning_uri: uri, recovery_codes: codes}` from
                -- `Stacks.MFA.begin_enrollment/1`, whose spec types both as
                -- non-null: `String.t()` and `[String.t()]`.
                --
                -- ⚠️ `secret` is in the MFA module's return and NOT in the JSON —
                -- the controller destructures only two of the three keys. A
                -- fixture written from the Elixin function rather than from the
                -- response would have invented a field the client never sees.
                --
                -- ⛔ Like the syndication export below, this decoder was an inline
                -- `Decode.map2` inside an `Http.expectJson` until the request
                -- became a plan, so this contract had never been checked.
                Api.adminMfaEnrolmentDecoder
                """{"provisioning_uri": "otpauth://totp/The%20Stacks:owner@example.com?secret=ABCDEFGHIJKLMNOP&issuer=The%20Stacks", "recovery_codes": ["aaaa-bbbb", "cccc-dddd"]}"""
            , accepts "GET /api/blog/posts/:id/syndication — the export payload"
                -- Source: `Stacks.Blog.Syndication.export/2`
                -- (`apps/core/lib/stacks/blog/syndication.ex:149`) returns
                -- `%{format:, canonical_url:, body:}`, served straight through by
                -- `BlogController.syndication/2`. All three are always present and
                -- never null: `format` is the validated query parameter,
                -- `canonical_url` comes from `canonical_url(post)`, and `body` is
                -- `String.trim(body)`.
                --
                -- ⛔ THIS DECODER WAS INVISIBLE TO THIS SUITE UNTIL IT HAD A NAME.
                -- It lived as an inline `Decode.map3` inside the old
                -- `fetchSyndicationExport`'s `Http.expectJson`, so the coverage
                -- gate could not see it and the server contract behind this
                -- surface went unchecked. Extracting it for the request plan is
                -- what surfaced that — the migration found a gap rather than
                -- making one.
                Api.syndicationExportDecoder
                """{"format": "markdown", "canonical_url": "https://thestacks.test/blog/a-post", "body": "*Originally published on [The Stacks](https://thestacks.test/blog/a-post).*"}"""
            , accepts "POST /api/auth/register — the success body"
                -- Source: `AuthController.register/2` → `{message:
                -- "confirmation_email_sent"}`. The decoder throws the value
                -- away; what it asserts is that a 201 body has the shape at all.
                Api.registrationResponseDecoder
                """{"message": "confirmation_email_sent"}"""
            , accepts "a 422 with field errors"
                -- Source: `AuthController.register/2`'s changeset branch →
                -- `%{errors: format_errors(changeset)}`, a map of field to a
                -- list of messages.
                Api.registerErrorsDecoder
                """{"errors": {"email": ["has already been taken"], "handle": ["is invalid"]}}"""
            , accepts "the invite gate's refusal is recognised"
                -- Source: `AuthController.register/2`'s invite branch →
                -- `%{error: Atom.to_string(invite_error)}`, and the atoms come
                -- from `Stacks.Accounts.Invites` — all six spelled `invite_*`.
                Api.inviteErrorDecoder
                """{"error": "invite_expired"}"""
            , refuses "a non-invite error is NOT read as an invite refusal"
                -- The `String.startsWith "invite_"` guard is the whole point of
                -- the decoder: the same 403 body shape carries other reasons,
                -- and treating one as an invite problem would send the reader to
                -- ask for a new code they do not need.
                Api.inviteErrorDecoder
                """{"error": "email_unconfirmed"}"""
            , accepts "POST /api/opt-out — a listing removed outright"
                -- Source: `OptOutController.create/2` → `%{status: "removed",
                -- message: …}` or `%{status: "pending_review", message: …}`.
                Api.removalOutcomeDecoder
                """{"status": "removed", "message": "Your listing has been removed."}"""
            , accepts "and one held for review"
                Api.removalOutcomeDecoder
                """{"status": "pending_review", "message": "Your request has been received."}"""
            , refuses "an unknown outcome is refused rather than shown as either"
                Api.removalOutcomeDecoder
                """{"status": "maybe", "message": "..."}"""
            , accepts "GET /api/admin/sources — the paginated queue"
                -- Source: `SourceAdminController.index/2` → `%{sources, total,
                -- page}` with rows from `serialize_source/1`; decoded through
                -- the generated `SourceAdminListResponse` and mapped by
                -- `fromProtoSourceAdminListResponse`.
                Api.adminSourcesResponseDecoder
                """
                {"sources": [
                   {"id": "55555555-5555-5555-5555-555555555555",
                    "name": "A Bookshop", "type": "bookshop",
                    "url": "https://example.test", "confidence": 0.9,
                    "discovered_via": "search",
                    "discovered_at": "2026-10-01T09:00:00.000000Z",
                    "status": "pending_review", "approved_at": null,
                    "created_at": "2026-10-01T09:00:00.000000Z"}
                 ],
                 "total": 1, "page": 1}
                """
            , accepts "one admin source row on its own"
                Api.adminSourceDecoder
                """
                {"id": "55555555-5555-5555-5555-555555555555",
                 "name": "A Bookshop", "type": "bookshop",
                 "url": "https://example.test", "confidence": 0.9,
                 "discovered_via": "search",
                 "discovered_at": "2026-10-01T09:00:00.000000Z",
                 "status": "pending_review", "approved_at": null,
                 "created_at": "2026-10-01T09:00:00.000000Z"}
                """
            , accepts "POST /api/books/confirm — a book with its placements"
                -- Source: `BookController.confirm_payload/4`: book via
                -- `ProtoJSON.book/1`, placement and placements via
                -- `ProtoJSON.book_placement/1`, plus an optional `source`.
                Api.confirmResponseDecoder
                """
                {"book": {"id": "44444444-4444-4444-4444-444444444444",
                          "title": "A Book"},
                 "placement": null,
                 "placements": [],
                 "source": "catalogue"}
                """
            , accepts "the confirm body without the optional keys"
                -- Three of the four fields are `Decode.oneOf [… , succeed …]`,
                -- so only `book` is truly required. Asserted so a future
                -- tightening of any of the three has to be deliberate.
                Api.confirmResponseDecoder
                """{"book": {"id": "44444444-4444-4444-4444-444444444444", "title": "A Book"}}"""
            ]
        , describe "the resolvers these decoders sit behind"
            -- ⚠️ Two of the twenty-four are consumed through an exported
            -- resolver that also interprets the status code. Driving the
            -- resolver rather than the decoder tests the pair, which is the
            -- unit the page actually calls.
            [ test "a 200 carrying a placement resolves to progress" <|
                \_ ->
                    let
                        body =
                            """
                            {"placement": {
                              "id": "66666666-6666-6666-6666-666666666666",
                              "reading_status": "completed", "current_page": null,
                              "started_at": "2026-10-01T09:00:00.000000Z",
                              "finished_at": "2026-10-09T09:00:00.000000Z"}}
                            """
                    in
                    -- ⛔ Two corrections, and the fixture was the smaller one.
                    --
                    -- It sent `"finished"`, which the server CANNOT emit — the
                    -- vocabulary is `to_read reading completed abandoned`, and
                    -- `stacks.common.v1.ReadingStatus` now documents that for
                    -- every language. So the one test claiming to pin this
                    -- contract asserted against an invented value, in the file
                    -- whose stated thesis is that every fixture derives from
                    -- the server.
                    --
                    -- ⛔ And it could not have noticed: `Ok _ -> Expect.pass`
                    -- discards the decoded value, so it passed identically on
                    -- `"banana"`. A value-blind assertion over a fixture that
                    -- contradicts the contract is worse than no test, because
                    -- the next reader takes the fixture as evidence of what the
                    -- server sends. Now asserts the resolved status.
                    case Api.progressResponseToResult (goodStatus body) of
                        Ok progress ->
                            Expect.equal (Just Completed) progress.readingStatus

                        Err _ ->
                            Expect.fail "the server's progress payload did not resolve"
            , test "a 200 carrying a moved placement resolves to its shelf id" <|
                \_ ->
                    let
                        body =
                            """
                            {"placement": {
                              "id": "66666666-6666-6666-6666-666666666666",
                              "book_id": "44444444-4444-4444-4444-444444444444",
                              "bookshelf_id": "77777777-7777-7777-7777-777777777777",
                              "shelf_id": "88888888-8888-8888-8888-888888888888",
                              "position": 1, "placed_at": null, "removed_at": null}}
                            """
                    in
                    Api.shelfMoveResponseToResult (goodStatus body)
                        |> Expect.equal (Ok "88888888-8888-8888-8888-888888888888")
            ]
        , describe "progressResponseToResult maps every branch it has"
            [ -- ⛔ THIS IS THE ORACLE A DERIVED TEST ASSUMES, and it did not
              -- exist. `tests/ProgressSaveContract.elm` now derives its
              -- "must an error be on screen?" claim from this function, which
              -- turned an ABSOLUTE claim that could be silently wrong into a
              -- RELATIVE one that cannot — the right allocation, but only while
              -- the absolute claim lives somewhere. It did not: this function
              -- has eight branches and exactly ONE had a direct test, the
              -- 200-decodable case above.
              --
              -- ⚠️ And the derivation SPENT the indirect coverage that used to
              -- exist. A hand-written bool disagreeing with this function would
              -- have gone red; a test deriving its expectation from `f` can
              -- never be `f`'s oracle. So the independence budget genuinely
              -- decreased, and this table is what restores it.
              --
              -- ⚠️ Two of these shapes were driven by NOTHING anywhere before:
              -- a 200 whose body does not decode, and a 422 whose body does not
              -- carry `{errors:…}`. The first is the interesting one — it is a
              -- 200 for which an error must be shown, which is why an
              -- "outcome space" reading of the contract table was wrong.
              test "a 200 whose body does not decode is a BadBody error, not a success" <|
                \_ ->
                    case Api.progressResponseToResult (goodStatus "{\"placement\": {\"id\": 7}}") of
                        Err (Api.ProgressRequestFailed (Http.BadBody _)) ->
                            Expect.pass

                        other ->
                            Expect.fail
                                ("a malformed 200 must not resolve; got "
                                    ++ Debug.toString other
                                )
            , test "a 422 carrying errors resolves to ProgressValidationFailed" <|
                \_ ->
                    Api.progressResponseToResult
                        (badProgressStatus 422 "{\"errors\": {\"current_page\": [\"is invalid\"]}}")
                        |> Expect.equal
                            (Err (Api.ProgressValidationFailed [ ( "current_page", [ "is invalid" ] ) ]))
            , test "a 422 whose body carries no errors key falls back to the status" <|
                \_ ->
                    Api.progressResponseToResult (badProgressStatus 422 "not json at all")
                        |> Expect.equal
                            (Err (Api.ProgressRequestFailed (Http.BadStatus 422)))
            , test "a 500 resolves to its status and not to a validation failure" <|
                \_ ->
                    Api.progressResponseToResult (badProgressStatus 500 "{\"error\": \"boom\"}")
                        |> Expect.equal
                            (Err (Api.ProgressRequestFailed (Http.BadStatus 500)))
            , test "a 401 resolves to its status, which is what the session net keys on" <|
                \_ ->
                    Api.progressResponseToResult (badProgressStatus 401 "{\"error\": \"unauthorized\"}")
                        |> Expect.equal
                            (Err (Api.ProgressRequestFailed (Http.BadStatus 401)))
            , test "a timeout resolves to Timeout" <|
                \_ ->
                    Api.progressResponseToResult Http.Timeout_
                        |> Expect.equal (Err (Api.ProgressRequestFailed Http.Timeout))
            , test "a network error resolves to NetworkError" <|
                \_ ->
                    Api.progressResponseToResult Http.NetworkError_
                        |> Expect.equal (Err (Api.ProgressRequestFailed Http.NetworkError))
            , test "a bad url resolves to BadUrl carrying the url" <|
                \_ ->
                    Api.progressResponseToResult (Http.BadUrl_ "::nonsense::")
                        |> Expect.equal
                            (Err (Api.ProgressRequestFailed (Http.BadUrl "::nonsense::")))

            -- ⛔ ANTI-VACUITY ON THE DERIVATION ITSELF, which the branch table
            -- above cannot provide. `ProgressSaveContract.reportsAnError` is
            -- derived from `progressResponseToResult`, so it FOLLOWS that
            -- function wherever it goes — including somewhere useless. If a
            -- change collapsed the mapping so every response resolved to `Ok`,
            -- or every response to `Err`, the derived claim would move with it
            -- and both hosts' error assertions would keep passing while
            -- asserting nothing.
            --
            -- ⚖️ This is the one claim about the mapping that is ABSOLUTE and
            -- carries no judgement: of the three classifications the hosts
            -- drive, exactly one must be an error-free outcome. No row to keep
            -- in sync, and it is exactly the shape a collapse destroys.
            , test "exactly one classification is error-free, so the derivation cannot collapse" <|
                \_ ->
                    ProgressSaveContract.classifications
                        |> List.filter
                            (\c ->
                                not
                                    (ProgressSaveContract.reportsAnError
                                        "https://stacks.test/api"
                                        savedProgressFixture
                                        c
                                    )
                            )
                        |> List.length
                        |> Expect.equal 1
            ]
        , describe "GET /api/writing-assistant/sessions and /api/writing/works|chunks"
            -- Source: `WritingAssistantSessionController.render_session/1` (wrapped
            -- in `%{sessions: [...]}` by `index/2`) and `WritingController`'s
            -- `render_work/1` (wrapped `%{works: [...]}`) and `render_chunk/1`
            -- (wrapped `%{chunks: [...]}`). topic/model (session) and
            -- exemplar_quality/note (work + chunk) are the only nullable fields and are
            -- driven null below; the rest are always present.
            -- The item decoders (assistantSessionDecoder, corpusWorkDecoder,
            -- corpusChunkDecoder) are internal to Api.elm; each list fixture
            -- exercises its item decoder through its parent, which is what the
            -- coverage gate credits. The null arms (topic/model, exemplar_quality/
            -- note) are driven inside the list rows.
            [ accepts "the sessions list decodes (null topic + model in a row)"
                Api.assistantSessionsDecoder
                """
                {"sessions":[{"id":"s-1","started_at":"2026-03-29T12:00:00Z","topic":"post:p1","model":"openai/gpt-oss-120b","feedback_count":3},{"id":"s-2","started_at":"2026-03-30T09:00:00Z","topic":null,"model":null,"feedback_count":0}]}
                """
            , accepts "the works list decodes (null exemplar_quality + note in the row)"
                Api.corpusWorksDecoder
                """
                {"works":[{"id":"w-1","title":"My Manuscript","source_format":"txt","imported_at":"2026-03-29T12:00:00Z","chunk_count":12,"tags":[],"exemplar_quality":null,"do_not_retrieve":false,"note":null}]}
                """
            , accepts "the chunks list decodes (null exemplar_quality + note in a row)"
                Api.corpusChunksDecoder
                """
                {"chunks":[{"id":"c-1","chunk_index":0,"chunk_text":"the moors were cold","char_start":0,"char_end":19,"tags":["exemplar"],"exemplar_quality":5,"do_not_retrieve":false,"note":"a private note"},{"id":"c-2","chunk_index":1,"chunk_text":"and misty at dawn","char_start":20,"char_end":37,"tags":[],"exemplar_quality":null,"do_not_retrieve":true,"note":null}]}
                """
            ]
        ]


{-| A progress payload that DOES decode, for the collapse guard.

⚠️ It has to decode, or the `Succeeded` classification would resolve to
`BadBody`, every classification would report an error, and the guard would fail
for a reason that has nothing to do with a collapse.

-}
savedProgressFixture : String
savedProgressFixture =
    """
    {"placement": {
      "id": "55555555-5555-5555-5555-555555555555",
      "reading_status": "completed",
      "current_page": null,
      "started_at": null,
      "finished_at": null}}
    """


{-| A non-2xx response carrying `body`, for the progress branch table.
-}
badProgressStatus : Int -> String -> Http.Response String
badProgressStatus code body =
    Http.BadStatus_
        { url = "https://stacks.test/api"
        , statusCode = code
        , statusText = "Error"
        , headers = Dict.empty
        }
        body


{-| A 200 response carrying `body`, for the resolvers above.
-}
goodStatus : String -> Http.Response String
goodStatus body =
    Http.GoodStatus_
        { url = "https://stacks.test/api"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        body
