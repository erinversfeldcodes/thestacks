module TestHelpers exposing
    ( AdminChromeTestModel
    , AuditLogTestModel
    , BookDetailTestModel
    , MetricsTestModel
    , MyPostsTestModel
    , ProfileTestModel
    , ReadingPileTestModel
    , UploadTestModel
    , adminChromeProgram
    , auditLogProgram
    , authedRequestFromSpec
    , bookDetailOverlayProgramWithOut
    , bookDetailProgram
    , bookDetailProgramWithOut
    , bookshelfProgram
    , bookshelfUndoProgram
    , creds
    , libraryProgram
    , loginProgram
    , loginProgramFrom
    , loginProgramWith
    , metricsProgram
    , myPostsProgram
    , namedPlacement
    , placementWithPages
    , profileProgram
    , profileShelfProgram
    , readingPileProgram
    , searchProgram
    , simulateAuthErrorResponse
    , simulateAuthResponse
    , simulateBookDetailResponse
    , simulateBookDetailResponseWithFormats
    , simulateBookDetailResponseWithPlacement
    , simulateBookDetailResponseWithPlacements
    , simulateBookDetailResponseWithVisibility
    , simulateBookDetailResponseWithWriting
    , simulateBookDetailResponseWithWritingStates
    , simulateBookPricesResponse
    , simulateBookResponse
    , simulateBookshelfErrorResponse
    , simulateBookshelfResponse
    , simulateConfirmMergeRequiredResponse
    , simulateConfirmResponse
    , simulateEffect
    , simulateEmptyBookPricesResponse
    , simulateMergeFormatResponse
    , simulateMultiShelfResponse
    , simulatePlacementFormatsResponse
    , simulatePlacementShelfResponse
    , simulatePlacementVisibilityResponse
    , simulateRegisterResponse
    , simulateRegisterValidationResponse
    , testBook
    , testPlacement
    , uploadProgram
    , uploadProgramFrom
    , uploadProgramWithInbox
    )

{-| Shared test infrastructure for elm-program-test based program tests.

Provides ProgramTest harnesses for each testable page, HTTP response
simulators, and test data builders.

-}

import Api
import Api.Url
import Components.AdminChrome as AdminChrome
import Dict
import Effect
import Html
import Http
import Json.Encode as Encode
import Navigation.Route exposing (Route)
import Page.Blog.MyPosts as MyPosts
import Page.BookDetail as BookDetail
import Page.Bookshelf as Bookshelf
import Page.Bookshelf.ReadingPile as ReadingPile
import Page.Login as Login
import Page.Metrics as Metrics
import Page.Profile as Profile
import Page.Search as Search
import Page.Settings.AuditLog as AuditLog
import Page.Upload as Upload
import ProgramTest exposing (ProgramDefinition, SimulatedEffect)
import SimulatedEffect.Cmd
import SimulatedEffect.Http
import SimulatedEffect.Process
import SimulatedEffect.Task
import Types.Book exposing (Book, Edition, VisibilityTier(..))
import Types.Placement exposing (Placement, readingStatusToString)
import Types.RemoteData
import Types.Visibility


{-| A reader's credentials for a test, from a bearer token alone.

⚠️ The CSRF half is `Nothing` because almost no test is about CSRF. A test that
IS about it passes `Api.credentials bearer (Just csrf)` directly, so the default
here cannot quietly satisfy an assertion that should have been explicit.

-}
creds : String -> Api.Credentials
creds bearer =
    Api.credentials bearer Nothing


{-| A default edition for tests.
-}
testEdition : Edition
testEdition =
    { id = "edition-test-001"
    , isbn = "9780141988511"
    , formatLabel = Just "Paperback"
    , coverImageUrl = Just "https://example.com/covers/habit.jpg"
    , pageCount = Just 371
    , publisher = Just "Random House"
    , publicationYear = Just 2012
    , isPrimary = True
    , verificationSource = "open_library"
    }


{-| A default book with all fields populated, suitable for use in any test.
-}
testBook : Book
testBook =
    { id = "book-test-001"
    , title = "The Power of Habit"
    , author = Just { id = "author-test-001", name = "Charles Duhigg", bio = Nothing, website = Nothing }
    , description = Just "A fascinating exploration of habit formation."
    , editions = [ testEdition ]
    , primaryEdition = Just testEdition
    , editionCount = 1
    , subjects = [ "Psychology", "Self-Help" ]
    , visibilityTier = Public
    , communityReadCount = 0
    }


{-| A placement wrapping a distinguishable book: its own book id and title, so
several of them can be told apart in the rendered DOM (each clickable spine
carries `id="spine-<bookId>"` and renders its title in `.book__title`).
-}
namedPlacement : String -> String -> Placement
namedPlacement bookId title =
    { testPlacement
        | id = "placement-" ++ bookId
        , book = Just { testBook | id = bookId, title = title }
    }


{-| A placement whose book has an explicit page count, which is what
`Components.Spine.spineWidth` (and therefore `groupIntoRows`) keys off.
-}
placementWithPages : String -> Int -> Placement
placementWithPages bookId pageCount =
    let
        edition =
            { testEdition | id = "edition-" ++ bookId, pageCount = Just pageCount }
    in
    { testPlacement
        | id = "placement-" ++ bookId
        , book =
            Just
                { testBook
                    | id = bookId
                    , editions = [ edition ]
                    , primaryEdition = Just edition
                }
    }


{-| A default placement wrapping testBook, suitable for bookshelf tests.
-}
testPlacement : Placement
testPlacement =
    { id = "placement-test-001"
    , book = Just testBook
    , position = Just 1
    , placedAt = Just "2025-01-15T10:30:00Z"
    , formats = []
    , personalRating = Nothing
    , notes = Nothing
    , bookshelfName = Just "library"
    , readingStatus = Nothing
    , currentPage = Nothing
    , startedAt = Nothing
    , finishedAt = Nothing
    , visibility = Nothing
    , hasUserWriting = False
    }


encodeEdition : Edition -> Encode.Value
encodeEdition edition =
    Encode.object
        ([ ( "id", Encode.string edition.id )
         , ( "isbn", Encode.string edition.isbn )
         , ( "is_primary", Encode.bool edition.isPrimary )
         ]
            ++ encodeMaybe "format_label" Encode.string edition.formatLabel
            ++ encodeMaybe "cover_image_url" Encode.string edition.coverImageUrl
            ++ encodeMaybe "page_count" Encode.int edition.pageCount
            ++ encodeMaybe "publisher" Encode.string edition.publisher
            ++ encodeMaybe "publication_year" Encode.int edition.publicationYear
        )


encodeBook : Book -> Encode.Value
encodeBook book =
    Encode.object
        ([ ( "id", Encode.string book.id )
         , ( "title", Encode.string book.title )
         , ( "author"
           , case book.author of
                Just author ->
                    Encode.object
                        ([ ( "id", Encode.string author.id )
                         , ( "name", Encode.string author.name )
                         ]
                            ++ (case author.bio of
                                    Just bio ->
                                        [ ( "bio", Encode.string bio ) ]

                                    Nothing ->
                                        []
                               )
                            ++ (case author.website of
                                    Just url ->
                                        [ ( "website", Encode.string url ) ]

                                    Nothing ->
                                        []
                               )
                        )

                Nothing ->
                    Encode.null
           )
         , ( "editions", Encode.list encodeEdition book.editions )
         , ( "edition_count", Encode.int book.editionCount )
         , ( "subjects", Encode.list Encode.string book.subjects )
         , ( "visibility_tier", encodeVisibilityTier book.visibilityTier )
         ]
            ++ encodeMaybe "description" Encode.string book.description
            ++ (case book.primaryEdition of
                    Just ed ->
                        [ ( "primary_edition", encodeEdition ed ) ]

                    Nothing ->
                        []
               )
        )


encodeVisibilityTier : VisibilityTier -> Encode.Value
encodeVisibilityTier tier =
    Encode.string <|
        case tier of
            Public ->
                "public"

            AgeGated ->
                "age_gated"

            Unlisted ->
                "unlisted"

            Private ->
                "private"


encodeMaybe : String -> (a -> Encode.Value) -> Maybe a -> List ( String, Encode.Value )
encodeMaybe key encoder maybeVal =
    case maybeVal of
        Just val ->
            [ ( key, encoder val ) ]

        Nothing ->
            []


encodePlacement : Placement -> Encode.Value
encodePlacement placement =
    Encode.object
        ([ ( "id", Encode.string placement.id ) ]
            ++ encodeMaybe "position" Encode.int placement.position
            ++ encodeMaybe "placed_at" Encode.string placement.placedAt
            ++ (case placement.book of
                    Just book ->
                        [ ( "book", encodeBook book ) ]

                    Nothing ->
                        []
               )
            ++ (case placement.personalRating of
                    Just rating ->
                        [ ( "personal_rating", Encode.int rating ) ]

                    Nothing ->
                        []
               )
            ++ (case placement.notes of
                    Just notes ->
                        [ ( "notes", Encode.string notes ) ]

                    Nothing ->
                        []
               )
            ++ (case placement.readingStatus of
                    Just status ->
                        [ ( "reading_status", Encode.string (readingStatusToString status) ) ]

                    Nothing ->
                        []
               )
            ++ encodeMaybe "current_page" Encode.int placement.currentPage
            ++ encodeMaybe "started_at" Encode.string placement.startedAt
            ++ encodeMaybe "finished_at" Encode.string placement.finishedAt
        )


{-| Create an HTTP response containing a single book JSON payload.
Parameters: bookId, title, authorName.
-}
simulateBookResponse : String -> String -> String -> Http.Response String
simulateBookResponse bookId title authorName =
    let
        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book"
                      , Encode.object
                            [ ( "id", Encode.string bookId )
                            , ( "title", Encode.string title )
                            , ( "author"
                              , Encode.object
                                    [ ( "id", Encode.string "author-1" )
                                    , ( "name", Encode.string authorName )
                                    ]
                              )
                            , ( "editions", Encode.list identity [] )
                            , ( "edition_count", Encode.int 0 )
                            , ( "subjects", Encode.list Encode.string [] )
                            , ( "visibility_tier", Encode.string "public" )
                            ]
                      )
                    , ( "placement", Encode.null )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| Create an HTTP response for a bookshelf listing.
Wraps placements in a single default shelf within the shelves response shape.
-}
simulateBookshelfResponse : List Placement -> Http.Response String
simulateBookshelfResponse placements =
    let
        shelfJson =
            Encode.object
                [ ( "id", Encode.string "shelf-default" )
                , ( "position", Encode.int 0 )
                , ( "placements", Encode.list encodePlacement placements )
                ]

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "shelves", Encode.list identity [ shelfJson ] ) ]
                )
    in
    Http.GoodStatus_
        { url = "/api/bookshelves/library"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| Create an HTTP response for a bookshelf listing carrying several shelves,
each with its own id, `position` and placements — the real
`GET /api/bookshelves/:name` shape. Unlike `simulateBookshelfResponse` (one
default shelf) this lets a test observe how the page flattens _across_ shelves,
which is what makes per-shelf ordering observable.
-}
simulateMultiShelfResponse : List { id : String, position : Int, placements : List Placement } -> Http.Response String
simulateMultiShelfResponse shelves =
    let
        encodeShelf shelf =
            Encode.object
                [ ( "id", Encode.string shelf.id )
                , ( "position", Encode.int shelf.position )
                , ( "placements", Encode.list encodePlacement shelf.placements )
                ]

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "shelves", Encode.list encodeShelf shelves ) ]
                )
    in
    Http.GoodStatus_
        { url = "/api/bookshelves/library"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| Create an error HTTP response for a bookshelf listing with the given status code.
-}
simulateBookshelfErrorResponse : Int -> Http.Response String
simulateBookshelfErrorResponse statusCode =
    Http.BadStatus_
        { url = "/api/bookshelves/library"
        , statusCode = statusCode
        , statusText = "Error"
        , headers = Dict.empty
        }
        ""


{-| Create an HTTP response for a successful merge-format call.
Parameters: bookId, editionId, isbn, formatLabel.
-}
simulateMergeFormatResponse : String -> String -> String -> String -> Http.Response String
simulateMergeFormatResponse bookId editionId isbn formatLabel =
    let
        json =
            Encode.encode 0
                (Encode.object
                    [ ( "edition"
                      , Encode.object
                            [ ( "id", Encode.string editionId )
                            , ( "isbn", Encode.string isbn )
                            , ( "is_primary", Encode.bool False )
                            , ( "format_label", Encode.string formatLabel )
                            ]
                      )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId ++ "/merge-format"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| Create a successful auth HTTP response.
Parameters: token, userId, email, displayName.
-}
simulateAuthResponse : String -> String -> String -> String -> Http.Response String
simulateAuthResponse bearer userId email displayName =
    let
        json =
            Encode.encode 0
                (Encode.object
                    [ ( "token", Encode.string bearer )
                    , ( "user"
                      , Encode.object
                            [ ( "id", Encode.string userId )
                            , ( "email", Encode.string email )
                            , ( "display_name", Encode.string displayName )
                            ]
                      )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/auth/login"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| A successful registration HTTP response (201 with confirmation message).
The backend returns `{"message": "confirmation_email_sent"}` on register — NOT
an auth response with a token.
-}
simulateRegisterResponse : Http.Response String
simulateRegisterResponse =
    Http.GoodStatus_
        { url = "/api/auth/register"
        , statusCode = 201
        , statusText = "Created"
        , headers = Dict.empty
        }
        (Encode.encode 0
            (Encode.object [ ( "message", Encode.string "confirmation_email_sent" ) ])
        )


{-| Create a 422 registration validation error response carrying per-field
error messages, mirroring the backend's `{"errors": {field: [msg,...]}}` shape
(see `format_errors/1` in the Elixir `ChangesetHelpers`).
-}
simulateRegisterValidationResponse : List ( String, List String ) -> Http.Response String
simulateRegisterValidationResponse fieldErrors =
    Http.BadStatus_
        { url = "/api/auth/register"
        , statusCode = 422
        , statusText = "Unprocessable Entity"
        , headers = Dict.empty
        }
        (Encode.encode 0
            (Encode.object
                [ ( "errors"
                  , Encode.object
                        (List.map
                            (\( field, messages ) -> ( field, Encode.list Encode.string messages ))
                            fieldErrors
                        )
                  )
                ]
            )
        )


{-| Create an auth error HTTP response with the given status code.
-}
simulateAuthErrorResponse : Int -> Http.Response String
simulateAuthErrorResponse statusCode =
    Http.BadStatus_
        { url = "/api/auth/login"
        , statusCode = statusCode
        , statusText = "Error"
        , headers = Dict.empty
        }
        ""


{-| An HTTP response for `GET /api/books/:id/prices`.

Two editions of one work at one store, which is the case the endpoint exists to
represent: shops stock whichever editions they stock, at different prices.

-}
simulateBookPricesResponse : String -> Http.Response String
simulateBookPricesResponse bookId =
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId ++ "/prices"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        """
        {"prices": [
          {"book_edition_id": "ed-1", "isbn": "9780749397050",
           "format_label": "Paperback", "store_id": "st-1",
           "store_name": "Exclusive Books", "price_cents": 40000,
           "currency": "ZAR", "in_stock": true,
           "url": "https://exclusivebooks.co.za/products/9780749397050",
           "scraped_at": "2026-07-28T06:00:00Z"},
          {"book_edition_id": "ed-2", "isbn": "9788497592581",
           "format_label": "Paperback", "store_id": "st-1",
           "store_name": "Exclusive Books", "price_cents": 41100,
           "currency": "ZAR", "in_stock": true,
           "url": "https://exclusivebooks.co.za/products/9788497592581",
           "scraped_at": "2026-07-28T06:00:00Z"}
        ]}
        """


{-| An empty price response — a book nothing has priced yet, which is the honest
default for most of the catalogue.
-}
simulateEmptyBookPricesResponse : String -> Http.Response String
simulateEmptyBookPricesResponse bookId =
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId ++ "/prices"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        """{"prices": []}"""


{-| Create an HTTP response containing a book detail JSON payload with no placement.
Uses encodeBook to create a proper response wrapping a Book value.
-}
simulateBookDetailResponse : String -> Book -> Http.Response String
simulateBookDetailResponse bookId book =
    let
        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book", encodeBook book )
                    , ( "placement", Encode.null )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| An HTTP response for `GET /api/books/:id` carrying a placement,
matching `ProtoJSON.book_placement/1` exactly: the take-list of
id/book\_id/personal\_rating/notes plus bookshelf\_name, formats,
visibility, bookshelf\_visibility. That allow-list is the whole
contract — fixtures must not invent keys the wire can never carry.
-}
simulateBookDetailResponseWithPlacement : String -> Book -> Placement -> Http.Response String
simulateBookDetailResponseWithPlacement bookId book placement =
    let
        placementJson =
            Encode.object
                ([ ( "id", Encode.string placement.id )
                 , ( "book_id", Encode.string bookId )
                 , ( "formats", Encode.list Encode.string [] )
                 , ( "visibility"
                   , placement.visibility
                        |> Maybe.map (Types.Visibility.toString >> Encode.string)
                        |> Maybe.withDefault Encode.null
                   )
                 ]
                    ++ (case placement.bookshelfName of
                            Just name ->
                                [ ( "bookshelf_name", Encode.string name ) ]

                            Nothing ->
                                []
                       )
                    ++ (case placement.personalRating of
                            Just rating ->
                                [ ( "personal_rating", Encode.int rating ) ]

                            Nothing ->
                                []
                       )
                    ++ (case placement.notes of
                            Just notes ->
                                [ ( "notes", Encode.string notes ) ]

                            Nothing ->
                                []
                       )
                )

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book", encodeBook book )
                    , ( "placement", placementJson )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| A book-detail response carrying SEVERAL placements of the same book — the
legal multi-shelf state. Each entry is `{placement_id, bookshelf_name}`;
the response emits both the `placements` list and the legacy singular
`placement` key (the first entry), exactly as the controller does.
-}
simulateBookDetailResponseWithPlacements :
    String
    -> Book
    -> List { placementId : String, bookshelfName : String }
    -> Http.Response String
simulateBookDetailResponseWithPlacements bookId book entries =
    let
        encodeOne entry =
            Encode.object
                [ ( "id", Encode.string entry.placementId )
                , ( "book_id", Encode.string bookId )
                , ( "bookshelf_name", Encode.string entry.bookshelfName )
                , ( "formats", Encode.list Encode.string [] )
                , ( "visibility", Encode.null )
                , ( "bookshelf_visibility", Encode.null )
                ]

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book", encodeBook book )
                    , ( "placement"
                      , entries
                            |> List.head
                            |> Maybe.map encodeOne
                            |> Maybe.withDefault Encode.null
                      )
                    , ( "placements", Encode.list encodeOne entries )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| A `POST /api/books/confirm` success body, exactly as
`StacksWeb.BookController.confirm_payload/4` builds it
(`apps/core/lib/stacks_web/controllers/book_controller.ex:97-106`) and as
`proto/stacks/api/v1/book_responses.proto`'s `BookConfirmResponse` declares it:
`book`, the singular `placement` this request produced or matched, the full
`placements` list, and — on the two non-created branches only — `source`.

`source` is `Nothing` for the 201 created branch (the controller omits the key
entirely there), `Just "catalogue"` when the work already existed and this
request placed it, and `Just "collection"` when it was already on the requested
bookshelf.

-}
simulateConfirmResponse :
    { statusCode : Int
    , bookId : String
    , title : String
    , authorName : String
    , source : Maybe String
    , placements : List { placementId : String, bookshelfName : String }
    }
    -> Http.Response String
simulateConfirmResponse config =
    let
        book =
            { testBook
                | id = config.bookId
                , title = config.title
                , author =
                    Just
                        { id = "author-confirm-1"
                        , name = config.authorName
                        , bio = Nothing
                        , website = Nothing
                        }
            }

        encodeOne entry =
            Encode.object
                [ ( "id", Encode.string entry.placementId )
                , ( "book_id", Encode.string config.bookId )
                , ( "bookshelf_name", Encode.string entry.bookshelfName )
                , ( "formats", Encode.list Encode.string [] )
                , ( "visibility", Encode.null )
                , ( "bookshelf_visibility", Encode.null )
                ]

        json =
            Encode.encode 0
                (Encode.object
                    ([ ( "book", encodeBook book )
                     , ( "placement"
                       , config.placements
                            |> List.head
                            |> Maybe.map encodeOne
                            |> Maybe.withDefault Encode.null
                       )
                     , ( "placements", Encode.list encodeOne config.placements )
                     ]
                        ++ encodeMaybe "source" Encode.string config.source
                    )
                )
    in
    Http.GoodStatus_
        { url = "/api/books/confirm"
        , statusCode = config.statusCode
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| The 409 `POST /api/books/confirm` body — `Books.confirm/2` found an
existing work whose title+author fuzzy-matches (Jaro-Winkler > 0.8) the
metadata this ISBN resolved to, so it refused to mint a second work and named
the one to merge into (`book_controller.ex:71-74`).
-}
simulateConfirmMergeRequiredResponse : String -> Http.Response String
simulateConfirmMergeRequiredResponse workId =
    Http.BadStatus_
        { url = "/api/books/confirm"
        , statusCode = 409
        , statusText = "Conflict"
        , headers = Dict.empty
        }
        (Encode.encode 0
            (Encode.object
                [ ( "error", Encode.string "merge_required" )
                , ( "work_id", Encode.string workId )
                ]
            )
        )


{-| A book-detail response carrying a placement with an explicit visibility and
a denormalised parent-shelf ceiling (`bookshelf_visibility`). Drives the
placement-visibility dropdown and its ceiling-greying.
-}
simulateBookDetailResponseWithVisibility : String -> Book -> String -> String -> Http.Response String
simulateBookDetailResponseWithVisibility bookId book visibility bookshelfVisibility =
    let
        placementJson =
            Encode.object
                [ ( "id", Encode.string "placement-vis-001" )
                , ( "formats", Encode.list Encode.string [] )
                , ( "bookshelf_name", Encode.string "library" )
                , ( "visibility", Encode.string visibility )
                , ( "bookshelf_visibility", Encode.string bookshelfVisibility )
                ]

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book", encodeBook book )
                    , ( "placement", placementJson )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| A book-detail response carrying the viewer's own posts about the book, in
the shape `BookController.render_book_detail/3` serialises them: a list of
`{id, title, published_at, publication_state}`, with `published_at` null for a
draft.

Takes the posts as `(id, title, maybeIsoDate)` triples and encodes them here
rather than accepting ready-made JSON, so a drift between this shape and the
controller's is a type error in the helper and not a silently-ignored key in
the decoder under test.

`publication_state` is derived from the date exactly as the controller derives
it, so this helper only ever produces payloads the server can actually produce.
For the states the server should NOT produce — published with no date, or no
state at all — use `simulateBookDetailResponseWithWritingStates`, which takes
the state verbatim. Keeping them apart matters: if this helper accepted an
arbitrary state, every existing test would be free to drift away from the
controller's shape without anything noticing.

-}
simulateBookDetailResponseWithWriting : String -> Book -> List ( String, String, Maybe String ) -> Http.Response String
simulateBookDetailResponseWithWriting bookId book posts =
    simulateBookDetailResponseWithWritingStates bookId
        book
        (List.map
            (\( postId, title, maybePublishedAt ) ->
                ( postId
                , title
                , ( maybePublishedAt
                  , if maybePublishedAt == Nothing then
                        Just "draft"

                    else
                        Just "published"
                  )
                )
            )
            posts
        )


{-| As `simulateBookDetailResponseWithWriting`, but the publication state is
given verbatim rather than derived — `Nothing` omits the key entirely.

This exists for the payloads the server should never send: a post marked
published with no date, and a post with no state at all (an older server, or a
response from a path the field has not reached). The view has a branch for each,
and a helper that derived the state could not reach them.

-}
simulateBookDetailResponseWithWritingStates :
    String
    -> Book
    -> List ( String, String, ( Maybe String, Maybe String ) )
    -> Http.Response String
simulateBookDetailResponseWithWritingStates bookId book posts =
    let
        encodePost ( postId, title, ( maybePublishedAt, maybeState ) ) =
            Encode.object
                ([ ( "id", Encode.string postId )
                 , ( "title", Encode.string title )
                 , ( "published_at"
                   , case maybePublishedAt of
                        Just publishedAt ->
                            Encode.string publishedAt

                        Nothing ->
                            Encode.null
                   )
                 ]
                    ++ (case maybeState of
                            Just state ->
                                [ ( "publication_state", Encode.string state ) ]

                            Nothing ->
                                []
                       )
                )

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book", encodeBook book )
                    , ( "placement", Encode.null )
                    , ( "placements", Encode.list identity [] )
                    , ( "my_writing", Encode.list encodePost posts )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| A book-detail response carrying a placement that already owns `formats`.
Drives the format picker, whose starting state decides which way a click
toggles.
-}
simulateBookDetailResponseWithFormats : String -> Book -> List String -> Http.Response String
simulateBookDetailResponseWithFormats bookId book formats =
    let
        placementJson =
            Encode.object
                [ ( "id", Encode.string "placement-fmt-001" )
                , ( "formats", Encode.list Encode.string formats )
                , ( "bookshelf_name", Encode.string "library" )
                ]

        json =
            Encode.encode 0
                (Encode.object
                    [ ( "book", encodeBook book )
                    , ( "placement", placementJson )
                    ]
                )
    in
    Http.GoodStatus_
        { url = "/api/books/" ++ bookId
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        json


{-| A successful `PUT /api/placements/:id/formats` response:
`{placement: {id, formats}}`.
-}
simulatePlacementFormatsResponse : String -> List String -> Http.Response String
simulatePlacementFormatsResponse placementId formats =
    Http.GoodStatus_
        { url = "/api/placements/" ++ placementId ++ "/formats"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        (Encode.encode 0
            (Encode.object
                [ ( "placement"
                  , Encode.object
                        [ ( "id", Encode.string placementId )
                        , ( "formats", Encode.list Encode.string formats )
                        ]
                  )
                ]
            )
        )


{-| A successful `PUT /api/placements/:id/shelf` response, in the shape
`ProtoJSON.placement_ref/1` emits: `{placement: {id, shelf_id, …}}`.

The `shelf_id` is a parameter rather than a copy of what was asked for, so a
test can hand back a DIFFERENT row and see whether the page believes the server
or itself.

-}
simulatePlacementShelfResponse : String -> String -> Http.Response String
simulatePlacementShelfResponse placementId shelfId =
    Http.GoodStatus_
        { url = "/api/placements/" ++ placementId ++ "/shelf"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        (Encode.encode 0
            (Encode.object
                [ ( "placement"
                  , Encode.object
                        [ ( "id", Encode.string placementId )
                        , ( "shelf_id", Encode.string shelfId )
                        , ( "position", Encode.int 0 )
                        ]
                  )
                ]
            )
        )


{-| A successful `PUT /api/placements/:id/visibility` response: `{id, visibility}`.
-}
simulatePlacementVisibilityResponse : String -> String -> Http.Response String
simulatePlacementVisibilityResponse placementId visibility =
    Http.GoodStatus_
        { url = "/api/placements/" ++ placementId ++ "/visibility"
        , statusCode = 200
        , statusText = "OK"
        , headers = Dict.empty
        }
        (Encode.encode 0
            (Encode.object
                [ ( "id", Encode.string placementId )
                , ( "visibility", Encode.string visibility )
                ]
            )
        )


{-| A simulated request derived from the REAL `Api.*` request definition.

Hand-copying the method/url/body here is the request-side twin of the decoder
mirrors removed: the copy and the fixture agree with each other while
drifting from production, and the drift is invisible — hardcoding
`Api.confirmBook`'s `shelf_name` left all 1,353 tests green. Deriving from
`Api.RequestSpec` means a change to the production request is a change to what
these tests assert against.

-}
authedRequestFromSpec :
    Api.RequestSpec
    -> Api.Credentials
    -> SimulatedEffect.Http.Expect msg
    -> SimulatedEffect msg
authedRequestFromSpec spec token expect =
    requestFromSpec spec (Just token) Nothing expect


{-| Run a page's `Effect` in the simulated runtime — the twin of
`Effect.perform`, and the reason a harness no longer decides for itself which
request a Msg fires.

`Effect.Custom` holds a real `Cmd` (a file picker, a focus task) that no
simulated runtime can run; it becomes no effect here, which is exactly what
these harnesses did with those before.

-}
simulateEffect : Effect.Effect msg -> SimulatedEffect msg
simulateEffect effect =
    case effect of
        Effect.None ->
            SimulatedEffect.Cmd.none

        Effect.Batch effects ->
            SimulatedEffect.Cmd.batch (List.map simulateEffect effects)

        Effect.Request plan ->
            requestFromSpec plan.spec
                plan.token
                plan.proof
                (SimulatedEffect.Http.expectStringResponse
                    (\result ->
                        case result of
                            Ok msg ->
                                msg

                            Err impossible ->
                                never impossible
                    )
                    (Ok << plan.onResponse)
                )

        Effect.Sleep millis msg ->
            SimulatedEffect.Task.perform (\_ -> msg) (SimulatedEffect.Process.sleep millis)

        Effect.Custom _ ->
            SimulatedEffect.Cmd.none


{-| `authedRequestFromSpec` for an optional-auth endpoint: the `Authorization`
header appears only when the viewer has a token, which is what
`Api.authHeaders` does on the production side.
-}
requestFromSpec :
    Api.RequestSpec
    -> Maybe Api.Credentials
    -> Maybe String
    -> SimulatedEffect.Http.Expect msg
    -> SimulatedEffect msg
requestFromSpec spec maybeToken maybeProof expect =
    SimulatedEffect.Http.request
        { method = spec.method
        , headers = authHeaderList spec.method maybeToken maybeProof
        , url = Api.Url.toString spec.url
        , body =
            case spec.body of
                Api.JsonBody value ->
                    SimulatedEffect.Http.jsonBody value

                -- ⚠️ A FILE BECOMES AN EMPTY BODY IN THE HARNESS, deliberately, and
                -- the limit is worth stating. `elm-program-test`'s simulated HTTP
                -- has no file body, so a test can see that a file-bodied request
                -- WAS MADE and to where, but cannot assert the bytes. Two requests
                -- are affected: the Goodreads import and the photograph upload.
                Api.FileBody _ ->
                    SimulatedEffect.Http.emptyBody

                Api.MultipartFile _ _ ->
                    SimulatedEffect.Http.emptyBody

                Api.NoBody ->
                    SimulatedEffect.Http.emptyBody
        , expect = expect
        , timeout = Nothing
        , tracker = Nothing
        }


{-| The harness's header list, derived from `Api.requestHeaders` rather than
decided again here.

⛔ This used to be its own `case maybeToken of` — a second, independent decision
about what an authenticated request carries. That is the exact shape this
module's own `Effect` docs describe: two decisions that each pass their own
tests while disagreeing with each other. Nothing compared them, so the two
could drift and the whole suite would stay green while every program test
asserted against a request production does not send.

⚖️ `SimulatedEffect.Http.Header` and `Http.Header` are different opaque types,
which is why the shared thing is header **data**: `Api.requestHeaders` returns
`List ( String, String )` and each runtime wraps it in its own type. That is the
whole reason the builder returns pairs instead of `Http.Header`.

⛔ **DERIVED BY `Api.planHeaders`, THE SAME FUNCTION PRODUCTION CALLS**, rather
than by a second rule that happens to agree. This used to be
`Api.requestHeaders method (Api.Optional maybeToken)` and it silently dropped
`plan.proof` — so for the nine sessionless writes (`Page/Login`,
`Page/Admin/Session`, `Page/ResetPassword`, `Page/ListingRemoval`) production
sent `X-CSRF-Token` and the harness sent `[]`.

⚠️ That is exactly the drift `Effect` exists to abolish — "two interpreters
deciding the same thing separately" — living inside the abstraction built to
prevent it, on the very header this work added. And the parity test written to
catch it could not: it drives only `GET`, and `csrfHeader` returns `[]` for
every safe method, so the dropped field was unobservable by construction in the
one place parity was asserted.

-}
authHeaderList : String -> Maybe Api.Credentials -> Maybe String -> List SimulatedEffect.Http.Header
authHeaderList method maybeToken maybeProof =
    Api.planHeaderPairs method maybeToken maybeProof
        |> List.map (\( name, value ) -> SimulatedEffect.Http.header name value)


{-| Harness model for the admin chrome: the chrome's own model plus the most
recent `OutMsg`, which is the only way "the session actually ended" is
observable — `Main` owns the admin token, so the chrome cannot show its own
removal.
-}
type alias AdminChromeTestModel =
    { chrome : AdminChrome.Model
    , lastOut : AdminChrome.OutMsg
    }


{-| Create a ProgramTest harness for the admin chrome, holding the admin token
the surfaces would have.

It renders production's own `AdminChrome.view` around an empty page, so the
button a test clicks is the button an operator clicks; and the request that
click produces comes from `AdminChrome.updateWithEffect` through
`simulateEffect`, so nothing here restates which endpoint sign-out calls.

-}
adminChromeProgram : Maybe Api.Credentials -> ProgramDefinition () AdminChromeTestModel AdminChrome.Msg (SimulatedEffect AdminChrome.Msg)
adminChromeProgram adminToken =
    ProgramTest.createElement
        { init =
            \() ->
                ( { chrome = AdminChrome.init, lastOut = AdminChrome.NoOut }
                , SimulatedEffect.Cmd.none
                )
        , update =
            \msg model ->
                let
                    ( newChrome, effect, out ) =
                        AdminChrome.updateWithEffect msg model.chrome adminToken
                in
                ( { chrome = newChrome, lastOut = out }, simulateEffect effect )
        , view = \model -> AdminChrome.view identity model.chrome (Html.text "")
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Create a ProgramTest harness for the Upload page. `ageGatingEnabled`
seeds the server-config flag so tests can drive both the
flag-on (age UI present) and flag-off (age UI hidden) states.
-}
uploadProgram : Bool -> Maybe Api.Credentials -> ProgramDefinition () Upload.Model Upload.Msg (SimulatedEffect Upload.Msg)
uploadProgram ageGatingEnabled maybeToken =
    uploadProgramWithInbox ageGatingEnabled maybeToken Types.RemoteData.NotAsked


{-| The upload page with an inbox already loaded.

The inbox lives on `Main`, not on `Page.Upload` — one list feeding both the
page's listing and the navigation badge, so the two cannot disagree — so it
arrives as a view argument rather than through this program's `update`. That
makes it a fixture here, which is exactly right: these tests are about what the
page does WITH the list, not about fetching it (`MainNavTest` covers the badge's
own reading of the same value, and `UploadControllerTest` covers the query).

-}
uploadProgramWithInbox :
    Bool
    -> Maybe Api.Credentials
    -> Types.RemoteData.RemoteData Http.Error (List Api.InboxItem)
    -> ProgramDefinition () Upload.Model Upload.Msg (SimulatedEffect Upload.Msg)
uploadProgramWithInbox ageGatingEnabled maybeToken inbox =
    let
        baseModel =
            Upload.init

        initModel =
            { baseModel | ageGatingEnabled = ageGatingEnabled }
    in
    ProgramTest.createElement
        { init = \() -> ( initModel, SimulatedEffect.Cmd.none )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Upload.updateWithEffect msg model maybeToken
                in
                ( newModel, simulateEffect effect )
        , view = \model -> Upload.view model maybeToken inbox
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Harness model for an Upload program test that needs the page's `OutMsg`.

`uploadProgram`'s update wrapper discards `Upload.update`'s third tuple element,
which is how a probe replacing `RefreshInbox` with `NoOut` once reddened
nothing. Recording the most recent `OutMsg` makes the signal the page sends
`Main` — a session it has decided is over, a stream to open — observable to a
test that drives the page through its own UI and its own requests.

-}
type alias MetricsTestModel =
    { page : Metrics.Model }


{-| Harness for the public transparency page.

⚖️ `Page.Metrics` has no `OutMsg` and no credential — it is the clearest example
of a `public` plan, and the harness exists to prove the request is reachable and
answerable rather than to watch for an expiry there is none of.

-}
metricsProgram : ProgramDefinition () MetricsTestModel Metrics.Msg (SimulatedEffect Metrics.Msg)
metricsProgram =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        Metrics.initWithEffect
                in
                ( { page = model }, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newPage, _ ) =
                        Metrics.update msg model.page
                in
                ( { page = newPage }, SimulatedEffect.Cmd.none )
        , view = \model -> Metrics.view model.page
        }
        |> ProgramTest.withSimulatedEffects identity


type alias ProfileTestModel =
    { page : Profile.Model
    , lastOut : Profile.OutMsg
    }


{-| Harness for a reader's public profile.

⛔ The interesting case here is NOT the one the authed pages have. This is a
`public` plan with an OPTIONAL credential, so the seam leaves a 401 to the page —
and the page's own reading of one is correct, because an anonymous request to a
public profile is answered rather than refused.

-}
profileProgram :
    Maybe Api.Credentials
    -> String
    -> ProgramDefinition () ProfileTestModel Profile.Msg (SimulatedEffect Profile.Msg)
profileProgram maybeToken handle =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        Profile.initWithEffect maybeToken handle
                in
                ( { page = model, lastOut = Profile.NoOut }, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newPage, _, out ) =
                        Profile.update msg model.page
                in
                ( { page = newPage, lastOut = out }, SimulatedEffect.Cmd.none )
        , view = \model -> Profile.view model.page
        }
        |> ProgramTest.withSimulatedEffects identity


type alias AuditLogTestModel =
    { page : AuditLog.Model
    , lastOut : AuditLog.OutMsg
    }


{-| Harness for the audit-log page.

⛔ This could not have been written before the page's request moved onto the
plan. `init` returned a `Cmd`, which `elm-program-test` cannot inspect or
answer — so there was no way to hand this page an HTTP response at all, and the
one branch worth testing (what a 401 means to a reader asking for their own
audit history) was unreachable from a test.

-}
auditLogProgram :
    Maybe Api.Credentials
    -> ProgramDefinition () AuditLogTestModel AuditLog.Msg (SimulatedEffect AuditLog.Msg)
auditLogProgram maybeToken =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        AuditLog.initWithEffect maybeToken
                in
                ( { page = model, lastOut = AuditLog.NoOut }, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newPage, _, out ) =
                        AuditLog.update msg model.page
                in
                ( { page = newPage, lastOut = out }, SimulatedEffect.Cmd.none )
        , view = \model -> AuditLog.view model.page
        }
        |> ProgramTest.withSimulatedEffects identity


type alias MyPostsTestModel =
    { page : MyPosts.Model
    , lastOut : MyPosts.OutMsg
    }


{-| Harness for the author's-own-posts page: the owner read is authenticated, so
this exists to hand the page a 401 and watch it route to `SessionExpired` rather
than render a generic load error.
-}
myPostsProgram :
    Maybe Api.Credentials
    -> Maybe String
    -> ProgramDefinition () MyPostsTestModel MyPosts.Msg (SimulatedEffect MyPosts.Msg)
myPostsProgram maybeToken currentUserId =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        MyPosts.initWithEffect maybeToken currentUserId
                in
                ( { page = model, lastOut = MyPosts.NoOut }, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newPage, _, out ) =
                        MyPosts.update msg model.page
                in
                ( { page = newPage, lastOut = out }, SimulatedEffect.Cmd.none )
        , view = \model -> MyPosts.view model.page
        }
        |> ProgramTest.withSimulatedEffects identity


type alias UploadTestModel =
    { page : Upload.Model
    , lastOut : Upload.OutMsg
    }


{-| An Upload harness started from a GIVEN model, recording each `OutMsg`.

⚠️ Seeded rather than driven from `Upload.init`, because the states worth
driving here sit behind a file picker and a live progress stream that no
simulated runtime can produce. The page's own `updateWithEffect` and its own
requests still do all the work from that point on — only the starting state is
a fixture.

-}
uploadProgramFrom :
    Upload.Model
    -> Maybe Api.Credentials
    -> ProgramDefinition () UploadTestModel Upload.Msg (SimulatedEffect Upload.Msg)
uploadProgramFrom startModel maybeToken =
    ProgramTest.createElement
        { init = \() -> ( { page = startModel, lastOut = Upload.NoOut }, SimulatedEffect.Cmd.none )
        , update =
            \msg model ->
                let
                    ( newPage, effect, out ) =
                        Upload.updateWithEffect msg model.page maybeToken
                in
                ( { page = newPage, lastOut = out }, simulateEffect effect )
        , view = \model -> Upload.view model.page maybeToken Types.RemoteData.NotAsked
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Create a ProgramTest harness for the Bookshelf page in its Library config.
-}
libraryProgram : Maybe Api.Credentials -> ProgramDefinition () Bookshelf.Model Bookshelf.Msg (SimulatedEffect Bookshelf.Msg)
libraryProgram =
    bookshelfProgram Bookshelf.libraryConfig


{-| Create a ProgramTest harness for `Page.Bookshelf` under any owner-mode
config. Library, Antilibrary and Wish List all render through this one module,
so the only thing that varies between them is the `Config` — pass
`Bookshelf.antiLibraryConfig` / `Bookshelf.wishListConfig` to drive those
surfaces.
-}
bookshelfProgram : Bookshelf.Config -> Maybe Api.Credentials -> ProgramDefinition () Bookshelf.Model Bookshelf.Msg (SimulatedEffect Bookshelf.Msg)
bookshelfProgram config maybeToken =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        Bookshelf.initWithEffect config maybeToken "test-user-id"
                in
                ( model, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Bookshelf.updateWithEffect msg model maybeToken
                in
                ( newModel, simulateEffect effect )
        , view = Bookshelf.view
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Harness model for the Reading Pile program test.

`Page.Bookshelf.ReadingPile.update` returns a third `OutMsg` element that the
page itself cannot observe — `Main` consumes it. Recording the most recent
`OutMsg` alongside the page model lets a program test assert the navigation
intent a book click produces rather than only the model
change, without reaching past the page into `Main`.

-}
type alias ReadingPileTestModel =
    { page : ReadingPile.Model
    , lastOut : ReadingPile.OutMsg
    }


{-| Create a ProgramTest harness for the Reading Pile page.
-}
readingPileProgram : Maybe Api.Credentials -> ProgramDefinition () ReadingPileTestModel ReadingPile.Msg (SimulatedEffect ReadingPile.Msg)
readingPileProgram maybeToken =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        ReadingPile.initWithEffect maybeToken
                in
                ( { page = model, lastOut = ReadingPile.NoOut }
                , simulateEffect effect
                )
        , update =
            \msg model ->
                let
                    ( newPage, effect, out ) =
                        ReadingPile.updateWithEffect msg model.page maybeToken
                in
                ( { page = newPage, lastOut = out }, simulateEffect effect )
        , view = \model -> ReadingPile.view model.page
        }
        |> ProgramTest.withSimulatedEffects identity


{-| A bookshelf harness for a reader who has just removed a book and been
returned to their shelf (extension,).

Seeds the toast through production's own `Bookshelf.withPendingUndo` — the
function `Main.applyPendingUndo` calls — rather than hand-building a model with
`undoToast` set. A harness that constructs the state directly would keep passing
if `withPendingUndo` stopped producing it.

Takes the `Config`, so the SAME setup drives the owner shelf and the read-only
profile shelf; `BookshelfUndoRemoveTest` runs both and requires them to differ.

-}
bookshelfUndoProgram :
    Bookshelf.Config
    -> Maybe Api.Credentials
    -> Bookshelf.Removal
    -> ProgramDefinition () Bookshelf.Model Bookshelf.Msg (SimulatedEffect Bookshelf.Msg)
bookshelfUndoProgram config maybeToken removal =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        Bookshelf.initWithEffect config maybeToken "test-user-id"

                    ( seeded, _ ) =
                        Bookshelf.withPendingUndo (Just removal) ( model, Cmd.none )
                in
                ( seeded, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Bookshelf.updateWithEffect msg model maybeToken
                in
                ( newModel, simulateEffect effect )
        , view = Bookshelf.view
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Create a ProgramTest harness for the read-only profile-shelf browse view
(`Page.Bookshelf` in its `profileConfig` — /).
-}
profileShelfProgram : Maybe Api.Credentials -> String -> String -> ProgramDefinition () Bookshelf.Model Bookshelf.Msg (SimulatedEffect Bookshelf.Msg)
profileShelfProgram maybeToken handle bookshelfName =
    let
        config =
            Bookshelf.profileConfig handle bookshelfName
    in
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        Bookshelf.initWithEffect config maybeToken "viewer-user-id"
                in
                ( model, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Bookshelf.updateWithEffect msg model maybeToken
                in
                ( newModel, simulateEffect effect )
        , view = Bookshelf.view
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Create a ProgramTest harness for the Search page.
-}
searchProgram : Maybe Api.Credentials -> ProgramDefinition () Search.Model Search.Msg (SimulatedEffect Search.Msg)
searchProgram maybeToken =
    ProgramTest.createElement
        { init = \() -> ( Search.init, SimulatedEffect.Cmd.none )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Search.updateWithEffect msg model maybeToken
                in
                ( newModel, simulateEffect effect )
        , view = Search.view (maybeToken /= Nothing)
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Create a ProgramTest harness for the Login page.
-}
loginProgram : ProgramDefinition () Login.Model Login.Msg (SimulatedEffect Login.Msg)
loginProgram =
    loginProgramFrom Login.Fresh


{-| The same harness, for a reader who arrived for a REASON.

`loginProgram` is this with `Fresh`. Deep-linked arrivals — `/forgot-password`,
`/resend-confirmation` — open the card on a mode an ordinary visitor cannot click
their way to, so driving those journeys means starting the program the way `Main`
starts it, from the arrival.

-}
loginProgramFrom : Login.Arrival -> ProgramDefinition () Login.Model Login.Msg (SimulatedEffect Login.Msg)
loginProgramFrom arrival =
    loginProgramWith Nothing arrival


{-| The login card for a reader whose page HAS handed it a CSRF proof.

⛔ **THE SHAPE NO HARNESS COULD BUILD UNTIL NOW**, and the gap it left was real:
every login program started from `Login.init Nothing`, so no `ProgramTest` in
the suite ever drove a request with `token = Nothing, proof = Just _` — the
exact shape of the nine sessionless writes. The simulated interpreter was
dropping `plan.proof` and nothing could see it.

⚖️ `loginProgram` is this with `Nothing`, so the ordinary cases are unchanged.

-}
loginProgramWith : Maybe String -> Login.Arrival -> ProgramDefinition () Login.Model Login.Msg (SimulatedEffect Login.Msg)
loginProgramWith proof arrival =
    ProgramTest.createElement
        { init = \() -> ( Login.init proof arrival, SimulatedEffect.Cmd.none )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Login.updateWithEffect msg model
                in
                ( newModel, simulateEffect effect )
        , view = Login.view
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Create a ProgramTest harness for the BookDetail page. Age-gating is
enabled so the 403-driven age-gate block renders under test; the
production default is off, which hides it (covered by the flag guard).
-}
bookDetailProgram : String -> Maybe Api.Credentials -> ProgramDefinition () BookDetail.Model BookDetail.Msg (SimulatedEffect BookDetail.Msg)
bookDetailProgram bookId maybeToken =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        BookDetail.initWithEffect bookId maybeToken Nothing
                in
                ( model, simulateEffect effect )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        BookDetail.updateWithEffect msg model maybeToken
                in
                ( newModel, simulateEffect effect )
        , view = BookDetail.view
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Harness model that records the most recent BookDetail `OutMsg` alongside the
page model. `Page.BookDetail.update` returns a third `OutMsg` element that the
page itself cannot observe — `Main` consumes it. Recording it (as
`ReadingPileTestModel` does for the Reading Pile) lets a program test assert the
navigation intent a confirmed remove produces (`NavigateTo previousRoute`)
rather than only the rendered model change.
-}
type alias BookDetailTestModel =
    { page : BookDetail.Model
    , lastOut : BookDetail.OutMsg
    }


{-| A BookDetail harness identical to `bookDetailProgram` except that it records
the page's `OutMsg`. `bookDetailProgram` discards it; this one keeps the latest
one so a test can observe `NavigateTo previousRoute` from a confirmed remove.
Takes the previous route so the navigation target is a concrete, asserted value.
-}
bookDetailProgramWithOut : String -> Maybe Api.Credentials -> Maybe Route -> ProgramDefinition () BookDetailTestModel BookDetail.Msg (SimulatedEffect BookDetail.Msg)
bookDetailProgramWithOut bookId maybeToken maybePreviousRoute =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        BookDetail.initWithEffect bookId maybeToken maybePreviousRoute
                in
                ( { page = model, lastOut = BookDetail.NoOut }
                , simulateEffect effect
                )
        , update =
            \msg model ->
                let
                    ( newModel, effect, out ) =
                        BookDetail.updateWithEffect msg model.page maybeToken
                in
                ( { page = newModel, lastOut = out }, simulateEffect effect )
        , view = \model -> BookDetail.view model.page
        }
        |> ProgramTest.withSimulatedEffects identity


{-| Like `bookDetailProgramWithOut`, but renders `BookDetail.overlayView` (the
modal chrome: backdrop, close button, focus sentinel) instead of the routed
`view`. Records the page's `OutMsg` so a test can assert that dismissing the
overlay via the X button or a backdrop click emits `RequestCloseOverlay`.
-}
bookDetailOverlayProgramWithOut : String -> Maybe Api.Credentials -> Maybe Route -> ProgramDefinition () BookDetailTestModel BookDetail.Msg (SimulatedEffect BookDetail.Msg)
bookDetailOverlayProgramWithOut bookId maybeToken maybePreviousRoute =
    ProgramTest.createElement
        { init =
            \() ->
                let
                    ( model, effect ) =
                        BookDetail.initWithEffect bookId maybeToken maybePreviousRoute
                in
                ( { page = model, lastOut = BookDetail.NoOut }
                , simulateEffect effect
                )
        , update =
            \msg model ->
                let
                    ( newModel, effect, out ) =
                        BookDetail.updateWithEffect msg model.page maybeToken
                in
                ( { page = newModel, lastOut = out }, simulateEffect effect )
        , view = \model -> BookDetail.overlayView model.page
        }
        |> ProgramTest.withSimulatedEffects identity
