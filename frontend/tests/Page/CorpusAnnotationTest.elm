module Page.CorpusAnnotationTest exposing (suite)

{-| The corpus annotation controls, read as the request plans they build.

Both cases drive `Corpus.updateWithEffect` and read the plan it would send,
exactly as `Page.SeamEffectTest` does. They are deliberately ANTI-VACUOUS:

  - the exemplar fixtures start with `exemplarQuality = Nothing`, so a
    `*ExemplarSet` that did nothing would leave `"exemplar_quality":null` in
    the body and the exact-body assertion would fail;
  - the work case posts to `/api/writing/works/...` (not `/chunks/...`) and
    carries the tags and exemplar the edit set, so it would fail if the save
    hit the chunk endpoint or if `workEdits` were never seeded on expand (an
    unseeded edit is a no-op, leaving the work's empty defaults in the body).

-}

import Api
import Api.Url
import Effect
import Expect
import Json.Encode as Encode
import Page.Settings.Corpus as Corpus
import Test exposing (Test, describe, test)
import TestHelpers


{-| Every request plan an effect tree holds, walking `Batch` — a `ToggleWork`
also fires a chunks GET, so recursing matters.
-}
plansIn : Effect.Effect msg -> List Api.RequestSpec
plansIn effect =
    case effect of
        Effect.Request plan ->
            [ plan.spec ]

        Effect.Batch effects ->
            List.concatMap plansIn effects

        _ ->
            []


{-| The compact JSON a plan's body encodes to, so a test can read the exact
fields the request carries. Only `JsonBody` is meaningful here.
-}
bodyString : Api.RequestSpec -> String
bodyString spec =
    case spec.body of
        Api.JsonBody value ->
            Encode.encode 0 value

        _ ->
            ""


sentRequest : Effect.Effect msg -> Maybe { method : String, url : String, body : String }
sentRequest effect =
    plansIn effect
        |> List.head
        |> Maybe.map
            (\spec ->
                { method = spec.method
                , url = Api.Url.toString spec.url
                , body = bodyString spec
                }
            )


aChunk : Api.CorpusChunk
aChunk =
    { id = "chunk-1"
    , chunkIndex = 0
    , chunkText = "Some of my own prose."
    , charStart = 0
    , charEnd = 21
    , tags = []
    , exemplarQuality = Nothing
    , doNotRetrieve = False
    , note = Nothing
    }


aWork : Api.CorpusWork
aWork =
    { id = "work-1"
    , title = "My Novel"
    , sourceFormat = "md"
    , importedAt = "2026-01-01"
    , chunkCount = 3
    , tags = []
    , exemplarQuality = Nothing
    , doNotRetrieve = False
    , note = Nothing
    }


suite : Test
suite =
    describe "Page.Settings.Corpus exemplar + work-level annotation"
        [ test "rating a chunk then saving posts the exemplar quality to the chunk endpoint" <|
            \() ->
                let
                    ( model0, _ ) =
                        Corpus.initWithEffect (Just (TestHelpers.creds "tok"))

                    ( withChunks, _, _ ) =
                        Corpus.updateWithEffect (Corpus.ChunksReceived (Ok [ aChunk ])) model0

                    ( rated, _, _ ) =
                        Corpus.updateWithEffect (Corpus.ExemplarSet "chunk-1" (Just 4)) withChunks

                    ( _, effect, _ ) =
                        Corpus.updateWithEffect (Corpus.SaveAnnotation "chunk-1") rated
                in
                sentRequest effect
                    |> Expect.equal
                        (Just
                            { method = "POST"
                            , url = "/api/writing/chunks/chunk-1/annotations"
                            , body = "{\"tags\":[],\"exemplar_quality\":4,\"do_not_retrieve\":false,\"note\":null}"
                            }
                        )
        , test "saving a whole-work annotation posts the edit's tags and exemplar to the WORK endpoint" <|
            \() ->
                let
                    ( model0, _ ) =
                        Corpus.initWithEffect (Just (TestHelpers.creds "tok"))

                    ( withWorks, _, _ ) =
                        Corpus.updateWithEffect (Corpus.WorksReceived (Ok [ aWork ])) model0

                    -- Expanding seeds workEdits from the loaded work; without it
                    -- the two field changes below would be no-ops.
                    ( expanded, _, _ ) =
                        Corpus.updateWithEffect (Corpus.ToggleWork "work-1") withWorks

                    ( tagged, _, _ ) =
                        Corpus.updateWithEffect (Corpus.WorkTagsChanged "work-1" "voice, lyrical") expanded

                    ( rated, _, _ ) =
                        Corpus.updateWithEffect (Corpus.WorkExemplarSet "work-1" (Just 3)) tagged

                    ( _, effect, _ ) =
                        Corpus.updateWithEffect (Corpus.SaveWorkAnnotation "work-1") rated
                in
                sentRequest effect
                    |> Expect.equal
                        (Just
                            { method = "POST"
                            , url = "/api/writing/works/work-1/annotations"
                            , body = "{\"tags\":[\"voice\",\"lyrical\"],\"exemplar_quality\":3,\"do_not_retrieve\":false,\"note\":null}"
                            }
                        )
        ]
