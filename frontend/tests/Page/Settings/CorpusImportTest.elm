module Page.Settings.CorpusImportTest exposing (suite)

{-| The corpus IMPORT flow, driven as a state machine through a `ProgramTest`.

`Page.CorpusAnnotationTest` and `Page.SeamEffectTest` cover the annotation and
chunk-fetch seams; the import branch (`GotFileUrl` → `SubmitImport` →
`ImportCompleted`) had no test. This drives it end to end: the base64 bytes
arrive (`GotFileUrl`), the reader presses Import, the request carries exactly
those bytes to the import endpoint, the page shows it is importing, and then
each terminal state — success, a plain failure, and the consent-off 403 — is
pinned.

The file picker itself (`ChooseFile` → `GotFile`) is NOT driven: `elm/file`
`File` values cannot be constructed in a pure test, so the harness seeds the
model at the point a file has been chosen (its base64 not yet resolved) and
drives from `GotFileUrl` onward — the first step a test CAN reach.

⛔ ANTI-VACUITY. The success path asserts the works list is RE-FETCHED after an
import (the refetch is the behaviour that makes a new work appear); the failure
path asserts it is NOT, so "success refetches" cannot be passing vacuously. The
request-body assertion carries the exact base64 the data-URL held after its
`;base64,` marker, so a `GotFileUrl` that forgot to strip the prefix would
change the body and red.

-}

import Dict
import Expect
import Http
import Page.Settings.Corpus as Corpus
import ProgramTest exposing (ProgramDefinition, SimulatedEffect)
import SimulatedEffect.Cmd
import Test exposing (Test, describe, test)
import Test.Html.Selector as Selector
import TestHelpers
import Types.RemoteData exposing (RemoteData(..))


{-| A model as it stands the instant after a `.txt` file has been chosen but
before its bytes have resolved: `picked` is set, `content` is still `Nothing`,
and the works list has already loaded (empty). Seeded directly because the step
that produces it, `GotFile`, needs an `elm/file` `File` no test can build.
-}
seeded : Corpus.Model
seeded =
    { works = Success []
    , picked = Just { name = "my-novel.txt", title = "My Novel", format = Just "txt", content = Nothing }
    , importing = NotAsked
    , expanded = Nothing
    , chunks = NotAsked
    , edits = Dict.empty
    , saving = Dict.empty
    , workEdits = Dict.empty
    , workSaving = Dict.empty
    , consentMissing = False
    , token = Just (TestHelpers.creds "tok")
    }


corpusProgram : Corpus.Model -> ProgramDefinition () Corpus.Model Corpus.Msg (SimulatedEffect Corpus.Msg)
corpusProgram startModel =
    ProgramTest.createElement
        { init = \() -> ( startModel, SimulatedEffect.Cmd.none )
        , update =
            \msg model ->
                let
                    ( newModel, effect, _ ) =
                        Corpus.updateWithEffect msg model
                in
                ( newModel, TestHelpers.simulateEffect effect )
        , view = Corpus.view
        }
        |> ProgramTest.withSimulatedEffects identity


{-| A data-URL carrying the base64 of "Hello world". `GotFileUrl` must keep only
the part after `;base64,`.
-}
helloDataUrl : String
helloDataUrl =
    "data:text/plain;base64,SGVsbG8gd29ybGQ="


importError : Int -> Http.Response String
importError statusCode =
    Http.BadStatus_
        { url = "/api/writing/import"
        , statusCode = statusCode
        , statusText = "Error"
        , headers = Dict.empty
        }
        "{\"error\":\"import_refused\"}"


suite : Test
suite =
    describe "Page.Settings.Corpus import flow"
        [ test "resolving the bytes then pressing Import posts exactly those bytes to the import endpoint" <|
            \() ->
                ProgramTest.start () (corpusProgram seeded)
                    |> ProgramTest.update (Corpus.GotFileUrl helloDataUrl)
                    |> ProgramTest.clickButton "Import"
                    |> ProgramTest.expectHttpRequest "POST"
                        "/api/writing/import"
                        (.body
                            >> Expect.equal
                                "{\"title\":\"My Novel\",\"format\":\"txt\",\"content\":\"SGVsbG8gd29ybGQ=\"}"
                        )

        -- ⚖️ The in-flight state is observable, and only once the import is
        -- actually submitted — not before. Asserting both directions stops this
        -- passing against a page that always claimed to be importing.
        , test "the page shows it is importing only after Import is pressed" <|
            \() ->
                ProgramTest.start () (corpusProgram seeded)
                    |> ProgramTest.update (Corpus.GotFileUrl helloDataUrl)
                    |> ProgramTest.ensureViewHasNot [ Selector.text "Importing your document..." ]
                    |> ProgramTest.clickButton "Import"
                    |> ProgramTest.expectViewHas [ Selector.exactText "Importing your document..." ]
        , test "a successful import re-fetches the works list" <|
            \() ->
                ProgramTest.start () (corpusProgram seeded)
                    |> ProgramTest.update (Corpus.GotFileUrl helloDataUrl)
                    |> ProgramTest.clickButton "Import"
                    |> ProgramTest.simulateHttpOk "POST" "/api/writing/import" "{}"
                    |> ProgramTest.expectHttpRequestWasMade "GET" "/api/writing/works"

        -- ⛔ ANTI-VACUITY for the case above: a FAILED import must NOT refetch.
        -- Without this, "success refetches" could be true of a page that always
        -- refetched, regardless of outcome.
        , test "a failed import shows an error and does NOT re-fetch the works list" <|
            \() ->
                ProgramTest.start () (corpusProgram seeded)
                    |> ProgramTest.update (Corpus.GotFileUrl helloDataUrl)
                    |> ProgramTest.clickButton "Import"
                    |> ProgramTest.simulateHttpResponse "POST" "/api/writing/import" (importError 500)
                    |> Expect.all
                        [ ProgramTest.expectViewHas
                            [ Selector.exactText "That import did not go through. Check the file and try again." ]
                        , ProgramTest.expectHttpRequests "GET"
                            "/api/writing/works"
                            (List.length >> Expect.equal 0)
                        ]
        , test "a 403 import means consent is off: the page shows the enable-the-assistant prompt" <|
            \() ->
                ProgramTest.start () (corpusProgram seeded)
                    |> ProgramTest.update (Corpus.GotFileUrl helloDataUrl)
                    -- Before the 403 the import form is on screen; afterwards it
                    -- is replaced by the consent prompt. The presence check makes
                    -- the absence check below non-vacuous.
                    |> ProgramTest.ensureViewHas [ Selector.exactText "Import a document" ]
                    |> ProgramTest.clickButton "Import"
                    |> ProgramTest.simulateHttpResponse "POST" "/api/writing/import" (importError 403)
                    |> Expect.all
                        [ ProgramTest.expectViewHas [ Selector.exactText "enable the writing assistant" ]
                        , ProgramTest.expectViewHasNot [ Selector.text "Import a document" ]
                        ]
        ]
