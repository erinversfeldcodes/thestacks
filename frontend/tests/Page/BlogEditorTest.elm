module Page.BlogEditorTest exposing (suite)

import Api
import Dict
import Expect
import Http
import Page.Blog.Editor as Editor exposing (Mode(..), Msg(..))
import Test exposing (Test, describe, test)
import Test.Html.Query as Query
import Test.Html.Selector as Selector
import TestHelpers
import Types.BlogPost exposing (Visibility(..))
import Types.RemoteData exposing (RemoteData(..))


token : Maybe Api.Credentials
token =
    Just (TestHelpers.creds "tok")


newModel : Editor.Model
newModel =
    Tuple.first (Editor.init New token)


{-| Feedback is rated against a turn in a saved post, so the panel is in Edit
mode (a post to talk about) and loaded.
-}
editModel : Editor.Model
editModel =
    { newModel | mode = Edit "post-1", loading = Success () }


suite : Test
suite =
    describe "Page.Blog.Editor"
        [ sessionExpiryStillSettlesTheFlag
        , describe "init"
            [ test "New mode defaults visibility to Owner" <|
                \_ ->
                    newModel.visibility |> Expect.equal Owner
            , test "New mode leaves saving as NotAsked" <|
                \_ ->
                    newModel.saving |> Expect.equal NotAsked
            ]
        , describe "SetVisibility parsing"
            [ test "\"owner\" parses to Owner" <|
                \_ ->
                    parseVisibility "owner" |> Expect.equal Owner
            , test "\"group\" parses to Group" <|
                \_ ->
                    parseVisibility "group" |> Expect.equal Group
            , test "\"platform\" parses to Platform" <|
                \_ ->
                    parseVisibility "platform" |> Expect.equal Platform
            , test "an unknown value falls back to Owner" <|
                \_ ->
                    parseVisibility "nonsense" |> Expect.equal Owner
            , test "SetVisibility resets saving to NotAsked" <|
                \_ ->
                    let
                        saved =
                            { newModel | saving = Success () }

                        ( model, _, _ ) =
                            Editor.update (SetVisibility "group") saved token
                    in
                    model.saving |> Expect.equal NotAsked
            ]
        , describe "SaveDraft"
            [ test "with a token sets saving to Loading" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update SaveDraft newModel token
                    in
                    model.saving |> Expect.equal Loading
            , test "without a token is a no-op" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update SaveDraft newModel Nothing
                    in
                    model.saving |> Expect.equal NotAsked
            , test "SaveCompleted Ok sets saving to Success" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (SaveCompleted (Ok "post-123")) newModel token
                    in
                    model.saving |> Expect.equal (Success ())
            , test "SaveCompleted Ok in New mode transitions to Edit mode" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (SaveCompleted (Ok "post-123")) newModel token
                    in
                    model.mode |> Expect.equal (Edit "post-123")
            , test "SaveCompleted Err sets saving to Failure" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (SaveCompleted (Err (Http.BadStatus 500))) newModel token
                    in
                    isFailure model.saving |> Expect.equal True
            ]
        , describe "Publish"
            [ test "with a token sets both publishing and saving to Loading" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update Publish newModel token
                    in
                    ( model.publishing, model.saving )
                        |> Expect.equal ( Loading, Loading )
            , test "without a token is a no-op" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update Publish newModel Nothing
                    in
                    model.publishing |> Expect.equal NotAsked
            , test "PublishCompleted Ok sets publishing to Success" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (PublishCompleted "post-123" (Ok ())) newModel token
                    in
                    model.publishing |> Expect.equal (Success ())
            , test "PublishCompleted Ok records the post id so the view can link to it" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (PublishCompleted "post-123" (Ok ())) newModel token
                    in
                    -- The post-publish "View post" link needs /blog/:id; before
                    -- this the id was discarded and the reader was stranded.
                    model.publishedId |> Expect.equal (Just "post-123")
            , test "PublishCompleted Err leaves publishedId unset (no link on failure)" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (PublishCompleted "post-123" (Err (Http.BadStatus 500))) newModel token
                    in
                    model.publishedId |> Expect.equal Nothing
            , test "PublishCompleted Err sets publishing to Failure" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (PublishCompleted "post-123" (Err (Http.BadStatus 500))) newModel token
                    in
                    isFailure model.publishing |> Expect.equal True
            ]
        , describe "per-turn feedback"
            [ test "RateTurn in Edit mode marks the turn Loading while the POST is in flight" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (RateTurn 0 "up") editModel token
                    in
                    Dict.get 0 model.feedback |> Expect.equal (Just Loading)
            , test "RateTurn without a token is a no-op (nothing to rate against)" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (RateTurn 0 "up") editModel Nothing
                    in
                    Dict.get 0 model.feedback |> Expect.equal Nothing
            , test "RateTurn is ignored once the turn is already rated" <|
                \_ ->
                    let
                        rated =
                            { editModel | feedback = Dict.fromList [ ( 0, Success () ) ] }

                        ( model, _, _ ) =
                            Editor.update (RateTurn 0 "down") rated token
                    in
                    -- still Success, not knocked back to Loading
                    Dict.get 0 model.feedback |> Expect.equal (Just (Success ()))
            , test "FeedbackSent Ok settles the turn to Success" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (FeedbackSent 0 (Ok ())) editModel token
                    in
                    Dict.get 0 model.feedback |> Expect.equal (Just (Success ()))
            , test "FeedbackSent Err settles the turn to Failure so it can be retried" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update (FeedbackSent 0 (Err (Http.BadStatus 500))) editModel token
                    in
                    case Dict.get 0 model.feedback of
                        Just (Failure _) ->
                            Expect.pass

                        _ ->
                            Expect.fail "expected the feedback to settle to Failure"
            ]
        ]


parseVisibility : String -> Visibility
parseVisibility raw =
    let
        ( model, _, _ ) =
            Editor.update (SetVisibility raw) newModel token
    in
    model.visibility


isFailure : RemoteData Http.Error () -> Bool
isFailure rd =
    case rd of
        Failure _ ->
            True

        _ ->
            False


{-| ⛔ A 401 must settle the in-flight flag, not just hand off the session.

All three completion handlers here returned `model` untouched on a 401 while
their own `else` branch recorded a `Failure`, so an expired session left
`saving`, `publishing` or `loading` on `Loading` forever — a disabled button or a
spinner with no response ever coming.

⚠️ And `SessionExpired` does NOT guarantee the reader is taken away from it.
`Main.handleSessionExpiry` parks the logout and asks JS for the stored auth; if
another tab has refreshed the token, `adoptExternalAuth` returns `AdoptAuth` and
the logout is CANCELLED. The reader stays on this page, which is precisely when
the stuck flag stops being invisible.

⚠️ Each case asserts the IN-FLIGHT PRECONDITION first. Without that, "the flag
is no longer Loading" is satisfied by the `NotAsked` a fresh model already
carries, and the test would pass against the defect it exists to catch — which
is how the sibling hosts' 401 path went unnoticed while their 500 path was
covered.

⛔ And each asserts the EXACT settled value, not merely `notEqual Loading`.
`notEqual Loading` is satisfied by `NotAsked` and by `Success ()` too, so the
minimal wrong fix — settle the flag, surface nothing — passed all three cases
while leaving the reader a re-enabled button and a save that had silently
vanished. "Not stuck" and "says why" are different claims and the weaker one
was standing in for both.

-}
sessionExpiryStillSettlesTheFlag : Test
sessionExpiryStillSettlesTheFlag =
    describe "a 401 settles the in-flight flag and hands off the session"
        [ test "SaveCompleted" <|
            \_ ->
                let
                    ( inFlight, _, _ ) =
                        Editor.update SaveDraft newModel token

                    ( settled, _, out ) =
                        Editor.update (SaveCompleted (Err (Http.BadStatus 401))) inFlight token
                in
                Expect.all
                    [ \_ -> inFlight.saving |> Expect.equal Loading
                    , \_ -> settled.saving |> Expect.equal (Failure (Http.BadStatus 401))
                    , \_ -> out |> Expect.equal Editor.SessionExpired
                    ]
                    ()
        , test "PublishCompleted" <|
            \_ ->
                let
                    ( inFlight, _, _ ) =
                        Editor.update Publish newModel token

                    ( settled, _, out ) =
                        Editor.update (PublishCompleted "post-123" (Err (Http.BadStatus 401))) inFlight token
                in
                Expect.all
                    [ \_ -> inFlight.publishing |> Expect.equal Loading
                    , \_ -> settled.publishing |> Expect.equal (Failure (Http.BadStatus 401))
                    , \_ -> out |> Expect.equal Editor.SessionExpired
                    ]
                    ()
        , test "PostLoaded" <|
            \_ ->
                let
                    inFlight =
                        Tuple.first (Editor.init (Edit "post-123") token)

                    ( settled, _, out ) =
                        Editor.update (PostLoaded (Err (Http.BadStatus 401))) inFlight token
                in
                Expect.all
                    [ \_ -> inFlight.loading |> Expect.equal Loading
                    , \_ -> settled.loading |> Expect.equal (Failure (Http.BadStatus 401))
                    , \_ -> out |> Expect.equal Editor.SessionExpired
                    ]
                    ()
        , describe "the publish error is actionable, not generic, on a 422"
            [ test "a 422 (title/body needed) tells the author exactly what to add" <|
                \_ ->
                    { editModel | publishing = Failure (Http.BadStatus 422) }
                        |> Editor.view
                        |> Query.fromHtml
                        |> Query.has [ Selector.exactText "Add a title and some text before publishing." ]
            , test "any other publish failure keeps the generic retry message" <|
                \_ ->
                    { editModel | publishing = Failure (Http.BadStatus 500) }
                        |> Editor.view
                        |> Query.fromHtml
                        |> Expect.all
                            [ Query.has [ Selector.exactText "Could not publish post. Please try again." ]
                            , -- Containment (not exactText) on the ABSENCE: an exact
                              -- negative fails open if the copy is reworded or appended.
                              Query.hasNot [ Selector.text "Add a title and some text before publishing." ]
                            ]
            ]
        , describe "the dialogue cold-start countdown"
            [ test "a warming reply starts the countdown and holds the prompt for a one-tap retry" <|
                \_ ->
                    let
                        ( model, _, _ ) =
                            Editor.update
                                (ChatReceived (Err (Http.BadBody "dialogue_warming:120")))
                                { editModel | chatPending = Just "What's my weakest claim?" }
                                token
                    in
                    Expect.all
                        [ \_ -> Expect.equal (Just 120) model.warming
                        , \_ -> Expect.equal "What's my weakest claim?" model.chatInput
                        , \_ -> Expect.equal Nothing model.chatPending
                        , \_ -> Expect.equal True (Editor.countingDown model)
                        ]
                        ()
            , test "CountdownTick ticks down and clears at zero (ending the countdown)" <|
                \_ ->
                    let
                        ( m2, _, _ ) =
                            Editor.update CountdownTick { editModel | warming = Just 2 } token

                        ( m3, _, _ ) =
                            Editor.update CountdownTick m2 token
                    in
                    Expect.all
                        [ \_ -> Expect.equal (Just 1) m2.warming
                        , \_ -> Expect.equal Nothing m3.warming
                        , \_ -> Expect.equal False (Editor.countingDown m3)
                        ]
                        ()
            , test "the countdown is shown as M:SS while warming" <|
                \_ ->
                    { editModel | warming = Just 118 }
                        |> Editor.view
                        |> Query.fromHtml
                        |> Query.has [ Selector.exactText "Warming up — try again in 1:58." ]
            ]
        ]
