module BlogEditorAssistantTest exposing (suite)

{-| The writing-assistant panel is reader-facing, so "it compiles" is not enough:
these render `Page.Blog.Editor.view` with a populated chat log and assert the
turn, its grounding citations, the ungrounded Socratic line, and the consent-gated
error all reach the DOM — the "built but not wired" defect class, caught without a
browser.
-}

import Api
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
    }


ungroundedTurn : Api.ChatTurn
ungroundedTurn =
    { response = "Tell me what you want the opening to do."
    , spans = []
    , grounded = Just False
    , refused = Nothing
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
        ]
