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
        ]
