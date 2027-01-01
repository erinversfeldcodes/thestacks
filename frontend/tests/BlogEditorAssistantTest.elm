module BlogEditorAssistantTest exposing (suite)

{-| The writing-assistant panel is reader-facing, so "it compiles" is not enough:
these render `Page.Blog.Editor.view` with a populated chat log and assert the
turn, its grounding citations, the ungrounded Socratic line, and the consent-gated
error all reach the DOM — the "built but not wired" defect class, caught without a
browser.
-}

import Api
import Dict
import Expect
import Http
import Json.Decode as Decode
import Page.Blog.Editor as Editor
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import Types.BlogPost exposing (Visibility(..))
import Types.RemoteData exposing (RemoteData(..))


groundedTurn : Api.ChatTurn
groundedTurn =
    { response = "What pulls you to that image?"
    , spans = [ "the moors were cold and misty at dawn" ]
    , grounded = Just True
    , refused = Nothing
    , groundedSource = Just "corpus"
    , publicSources = []
    }


{-| A corpus-grounded turn as it comes BACK from persisted history: the response
and grounding survive, but the citation spans are the author's own writing and are
not persisted (§4b), so they arrive empty. It must still wear the grounded badge —
and must NOT claim "no passages bore on this", which is the UNgrounded message.
-}
restoredCorpusTurn : Api.ChatTurn
restoredCorpusTurn =
    { response = "Which of those two readings do you believe?"
    , spans = []
    , grounded = Just True
    , refused = Nothing
    , groundedSource = Just "corpus"
    , publicSources = []
    }


ungroundedTurn : Api.ChatTurn
ungroundedTurn =
    { response = "Tell me what you want the opening to do."
    , spans = []
    , grounded = Just False
    , refused = Nothing
    , groundedSource = Just "none"
    , publicSources = []
    }


refusedTurn : Api.ChatTurn
refusedTurn =
    { response = "I won't write it for you — tell me what you're trying to work out."
    , spans = []
    , grounded = Nothing
    , refused = Just "ghostwriting"
    , groundedSource = Nothing
    , publicSources = []
    }


{-| The awkward-but-real case: the model DID retrieve passages, but its answer
wandered off them, so the server marks the turn ungrounded. The panel must not
dress the retrieved spans up as grounding the turn never had.
-}
retrievedButUnanchoredTurn : Api.ChatTurn
retrievedButUnanchoredTurn =
    { response = "Say more about what you mean by that."
    , spans = [ "the moors were cold and misty at dawn" ]
    , grounded = Just False
    , refused = Nothing
    , groundedSource = Just "none"
    , publicSources = []
    }


modelWith : List { prompt : String, reply : Result Http.Error Api.ChatTurn } -> Editor.Model
modelWith chatLog =
    -- The panel only renders in Edit mode (a saved post to talk about) and once
    -- the post has loaded, so loading is Success.
    { mode = Editor.Edit "post-1"
    , title = "Reading the unconsoled"
    , body = "I'm reading the unconsoled and feel very consoled by it."
    , visibility = Owner
    , saving = NotAsked
    , publishing = NotAsked
    , loading = Success ()
    , publishedId = Nothing
    , chatInput = ""
    , chatLog = chatLog
    , chatPending = Nothing
    , feedback = Dict.empty
    , assistantOpen = True
    , writingAssistantAvailable = True
    , restoredCount = 0
    , warming = Nothing
    }


suite : Test
suite =
    describe "the blog editor's writing-assistant panel renders its turns"
        [ test "the panel, a turn's response and its grounding citation all reach the DOM" <|
            \_ ->
                modelWith
                    [ { prompt = "What was the weather like on the moors?", reply = Ok groundedTurn }
                    , { prompt = "Is the opening strong?", reply = Ok ungroundedTurn }
                    ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.exactText "Writing assistant" ]
                        , Query.has [ Selector.exactText "What pulls you to that image?" ]
                        , Query.has [ Selector.class "writing-assistant__citation" ]
                        , Query.has [ Selector.exactText "the moors were cold and misty at dawn" ]
                        ]
        , test "an ungrounded turn says it is asking rather than asserting" <|
            \_ ->
                modelWith [ { prompt = "Is the opening strong?", reply = Ok ungroundedTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.exactText "No passages from your own writing bore on this, so I'm asking rather than asserting." ]
        , test "a consent-gated 403 tells the author to grant consent, not to retry" <|
            \_ ->
                modelWith [ { prompt = "Help me think this through", reply = Err (Http.BadStatus 403) } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.exactText "The writing assistant needs your consent — enable it in your privacy settings, then ask again." ]
        , test "a dialogue-unavailable reply says the backend isn't available, not a transient 'try again'" <|
            \_ ->
                modelWith [ { prompt = "Help me think this through", reply = Err (Http.BadBody "dialogue_unavailable") } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.exactText "The writing assistant is offline right now." ]
        , test "when the backend is unavailable, the input is DISABLED and a notice explains why (proactive)" <|
            \_ ->
                let
                    model =
                        modelWith []
                in
                { model | writingAssistantAvailable = False }
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has
                            [ Selector.exactText "The writing assistant is offline right now — your draft still saves and publishes." ]
                        , Query.has [ Selector.class "writing-assistant__input", Selector.disabled True ]
                        ]
        , test "when the backend is available, the input is enabled and there is no offline notice" <|
            \_ ->
                let
                    model =
                        modelWith []
                in
                { model | writingAssistantAvailable = True }
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.class "writing-assistant__input", Selector.disabled False ]
                        , Query.hasNot
                            [ Selector.exactText "The writing assistant is offline right now — your draft still saves and publishes." ]
                        ]
        , test "a grounded turn wears the grounded badge, not agreeable filler" <|
            \_ ->
                modelWith [ { prompt = "What was the weather?", reply = Ok groundedTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.class "writing-assistant__grounding--yes"
                        , Selector.exactText "Grounded in your corpus"
                        ]
        , test "an ungrounded turn wears the ungrounded badge honestly" <|
            \_ ->
                modelWith [ { prompt = "Is the opening strong?", reply = Ok ungroundedTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Query.has
                        [ Selector.class "writing-assistant__grounding--no"
                        , Selector.exactText "Ungrounded — take this as a question, not a verdict"
                        ]
        , test "retrieved-but-unanchored spans are shown without claiming grounding" <|
            \_ ->
                modelWith [ { prompt = "Tell me more", reply = Ok retrievedButUnanchoredTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ -- the spans still reach the DOM (every turn renders its citations)
                          Query.has [ Selector.exactText "the moors were cold and misty at dawn" ]
                        , -- but the label does not lie about what they did
                          Query.has
                            [ Selector.exactText "Retrieved from your writing, but this turn doesn't lean on them:" ]
                        , Query.has [ Selector.class "writing-assistant__grounding--no" ]
                        ]
        , test "a refusal gets a boundary treatment, named plainly, not a normal answer" <|
            \_ ->
                modelWith [ { prompt = "Write my second paragraph", reply = Ok refusedTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.class "writing-assistant__bubble--boundary" ]
                        , Query.has
                            [ Selector.exactText "I won't write it for you — but I'll help you think it through." ]
                        , Query.has
                            [ Selector.exactText "I won't write it for you — tell me what you're trying to work out." ]
                        , -- a refusal is not dressed up with a grounding badge
                          Query.hasNot [ Selector.class "writing-assistant__grounding" ]
                        ]
        , test "an answered turn offers up/down feedback buttons" <|
            \_ ->
                modelWith [ { prompt = "What pulls you?", reply = Ok groundedTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.class "writing-assistant__feedback-button" ]
                        , Query.has [ Selector.exactText "Useful" ]
                        , Query.has [ Selector.exactText "Not useful" ]
                        ]
        , test "a RESTORED turn (prior session) shows NO rating controls — rating would mis-attribute" <|
            \_ ->
                let
                    base =
                        modelWith [ { prompt = "earlier question", reply = Ok groundedTurn } ]
                in
                -- restoredCount = 1 marks that single turn as restored/read-only.
                { base | restoredCount = 1 }
                    |> Editor.view
                    |> Query.fromHtml
                    |> Query.hasNot [ Selector.class "writing-assistant__feedback-button" ]
        , test "a turn already rated shows a quiet acknowledgement, not the buttons" <|
            \_ ->
                let
                    base =
                        modelWith [ { prompt = "What pulls you?", reply = Ok groundedTurn } ]
                in
                { base | feedback = Dict.fromList [ ( 0, Success () ) ] }
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has [ Selector.exactText "Noted — thank you." ]
                        , Query.hasNot [ Selector.class "writing-assistant__feedback-button" ]
                        ]
        , test "a RESTORED corpus turn wears its badge but does not claim 'no passages' (spans aren't persisted)" <|
            \_ ->
                modelWith [ { prompt = "Which reading is right?", reply = Ok restoredCorpusTurn } ]
                    |> Editor.view
                    |> Query.fromHtml
                    |> Expect.all
                        [ Query.has
                            [ Selector.class "writing-assistant__grounding--yes"
                            , Selector.exactText "Grounded in your corpus"
                            ]
                        , Query.hasNot
                            [ Selector.exactText "No passages from your own writing bore on this, so I'm asking rather than asserting." ]
                        ]
        , describe "restoredTurnsDecoder — a draft's persisted conversation comes back in full"
            [ test "reconstructs each turn; public sources survive, corpus spans do not" <|
                \_ ->
                    let
                        json =
                            """
                            { "turns":
                              [ { "prompt": "where do I start?"
                                , "response": "What pulls you to these books?"
                                , "grounded": false
                                , "grounded_source": "public"
                                , "refused": null
                                , "public_sources":
                                  [ { "title": "A Review", "url": "https://example.test/r", "snippet": "s" } ]
                                }
                              , { "prompt": "and the theme?"
                                , "response": "Which feels most alive?"
                                , "grounded": true
                                , "grounded_source": "corpus"
                                , "refused": null
                                , "public_sources": []
                                }
                              ]
                            }
                            """
                    in
                    case Decode.decodeString Api.restoredTurnsDecoder json of
                        Ok [ first, second ] ->
                            Expect.all
                                [ \_ -> Expect.equal "where do I start?" first.prompt
                                , \_ -> Expect.equal (Just "public") first.turn.groundedSource
                                , \_ -> Expect.equal 1 (List.length first.turn.publicSources)
                                , \_ -> Expect.equal [] first.turn.spans
                                , \_ -> Expect.equal (Just "corpus") second.turn.groundedSource
                                , \_ -> Expect.equal "Which feels most alive?" second.turn.response
                                ]
                                ()

                        _ ->
                            Expect.fail "expected exactly two decoded turns"
            ]
        ]
