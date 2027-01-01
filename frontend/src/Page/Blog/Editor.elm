module Page.Blog.Editor exposing
    ( Mode(..)
    , Model
    , Msg(..)
    , OutMsg(..)
    , countingDown
    , init
    , update
    , view
    , withAssistantAvailable
    )

import Api
import Components.SaveButton as SaveButton
import Dict exposing (Dict)
import Effect
import Html exposing (Html, a, aside, blockquote, button, div, h1, h2, label, option, p, select, span, text, textarea)
import Html.Attributes exposing (attribute, class, disabled, href, placeholder, rel, rows, selected, target, type_, value)
import Html.Events exposing (onClick, onInput)
import Http
import Json.Decode as Decode
import Types.BlogPost exposing (BlogPost, Visibility(..), visibilityToString)
import Types.RemoteData exposing (RemoteData(..))


type Mode
    = New
    | Edit String


type alias Model =
    { mode : Mode
    , title : String
    , body : String
    , visibility : Visibility
    , saving : RemoteData Http.Error ()
    , publishing : RemoteData Http.Error ()
    , loading : RemoteData Http.Error ()

    -- Set to `Just postId` on a successful publish so the view can offer a
    -- "View post" link to /blog/:id. Kept separate from `publishing` (which
    -- stays `()`) so the SaveButton's state type is untouched.
    , publishedId : Maybe String

    -- The writing-assistant side panel's state: the draft in the box, the
    -- finished exchanges, and the prompt currently awaiting a turn.
    , chatInput : String
    , chatLog : List ChatExchange
    , chatPending : Maybe String

    -- A reader's up/down rating per turn, keyed by the turn's index in
    -- `chatLog`. Absent = not yet rated; `Loading` while the POST is in
    -- flight; `Success` once the server has recorded it; `Failure` lets the
    -- author try again. One rating per turn — a second tap on a settled turn
    -- is ignored.
    , feedback : Dict Int (RemoteData Http.Error ())

    -- Whether the writing-assistant drawer is slid open. Closed by default so
    -- the editor keeps the full width until the author summons the coach.
    , assistantOpen : Bool

    -- Whether the dialogue backend is up (from `GET /api/config`). Defaults True
    -- (fail-open); Main sets it on the page and on the late-arriving config
    -- port. When false the input is disabled with a notice — the assistant is a
    -- separate service and this says so before a turn is attempted.
    , writingAssistantAvailable : Bool

    -- How many turns at the front of `chatLog` were RESTORED from a prior
    -- session (prepended by `HistoryLoaded`). They are read-only: rating one
    -- would post feedback against the current session under the wrong index, so
    -- the panel shows no rating controls for the first `restoredCount` turns.
    , restoredCount : Int

    -- When a turn comes back "warming" (the dialogue GPU is cold-starting), the
    -- seconds left to retry. Ticks down once a second (Main subscribes while
    -- this is `Just`); the input is held and the prompt kept so the retry is one
    -- tap. `Nothing` outside a cold start.
    , warming : Maybe Int
    }


type alias ChatExchange =
    { prompt : String
    , reply : Result Http.Error Api.ChatTurn
    }


type Msg
    = SetTitle String
    | SessionExpiryDetected
    | SetBody String
    | SetVisibility String
    | SaveDraft
    | Publish
    | SaveCompleted (Result Http.Error String)
    | PublishCompleted String (Result Http.Error ())
    | PostLoaded (Result Http.Error BlogPost)
    | HistoryLoaded (Result Http.Error (List Api.RestoredTurn))
    | WarmupAcked
    | CountdownTick
    | SetChatInput String
    | SendChat
    | ChatReceived (Result Http.Error Api.ChatTurn)
    | RateTurn Int String
    | FeedbackSent Int (Result Http.Error ())
    | ToggleAssistant


type OutMsg
    = NoOut
    | SessionExpired
      -- The first save of a NEW post returns its id so the shell can replace the
      -- URL with /blog/:id/edit — making the saved draft bookmarkable and
      -- reload-safe instead of stranded on /blog/new. Carried as a String so the
      -- editor need not depend on the route module.
    | DraftUrlReady String


init : Mode -> Maybe Api.Credentials -> ( Model, Cmd Msg )
init mode maybeToken =
    let
        baseModel =
            { mode = mode
            , title = ""
            , body = ""
            , visibility = Owner
            , saving = NotAsked
            , publishing = NotAsked
            , loading = NotAsked
            , publishedId = Nothing
            , chatInput = ""
            , chatLog = []
            , chatPending = Nothing
            , feedback = Dict.empty
            , assistantOpen = False
            , writingAssistantAvailable = True
            , restoredCount = 0
            , warming = Nothing
            }

        cmd =
            case mode of
                Edit postId ->
                    Cmd.batch
                        [ Effect.perform
                            (Effect.public (Api.blogPostRequest postId)
                                maybeToken
                                Nothing
                                (Api.resolveJson
                                    (Decode.field "post" Types.BlogPost.blogPostDecoder)
                                    >> PostLoaded
                                )
                            )
                        , case maybeToken of
                            Just token ->
                                -- Restore the writing-assistant conversation for
                                -- this draft. Best-effort (no consent → no
                                -- history); failure leaves the panel empty.
                                Effect.perform
                                    (Effect.authed (Api.assistantTurnsRequest postId)
                                        token
                                        { onExpired = SessionExpiryDetected
                                        , onResponse =
                                            Api.resolveJson Api.restoredTurnsDecoder
                                                >> HistoryLoaded
                                        }
                                    )

                            Nothing ->
                                Cmd.none

                        -- Opening the editor is "starting to write" — warm the
                        -- dialogue model now so it is hot by the time they ask.
                        , warmupCmd maybeToken
                        ]

                New ->
                    warmupCmd maybeToken
    in
    ( case mode of
        Edit _ ->
            { baseModel | loading = Loading }

        New ->
            baseModel
    , cmd
    )


{-| Set whether the dialogue backend is available. Main calls this when the page
is created and again when the `writingAssistantConfig` port delivers the server's
value a beat after boot, so an editor opened before the fetch resolved still
reflects the truth.
-}
withAssistantAvailable : Bool -> Model -> Model
withAssistantAvailable available model =
    { model | writingAssistantAvailable = available }


{-| Fire the dialogue warm-up (fire-and-forget) if the author is authenticated —
called when the editor opens and when the assistant panel is opened, so the
scale-to-zero model is already warming before they ask. The server answers 202
immediately; the response is ignored. The server gates it on consent, so this
never warms the backend for a reader who is only cataloguing books.
-}
warmupCmd : Maybe Api.Credentials -> Cmd Msg
warmupCmd maybeToken =
    case maybeToken of
        Just token ->
            Effect.perform
                (Effect.authed Api.warmupRequest
                    token
                    { onExpired = SessionExpiryDetected

                    -- Fire-and-forget: the warm-up's outcome is ignored (session
                    -- expiry still routes through onExpired), so the response maps
                    -- to a payload-free WarmupAcked.
                    , onResponse = \_ -> WarmupAcked
                    }
                )

        Nothing ->
            Cmd.none


{-| True while a cold-start countdown is running. Main subscribes to the
per-second tick only when this holds, so there is no idle timer otherwise.
-}
countingDown : Model -> Bool
countingDown model =
    model.warming /= Nothing


{-| A "warming" reply carries the server's retry estimate as the BadBody string
`"dialogue_warming:<seconds>"` (the server funnels the cold-start signal into
this one shape). Parse the seconds out; `Nothing` for any other reply.
-}
warmingSeconds : Result Http.Error Api.ChatTurn -> Maybe Int
warmingSeconds reply =
    case reply of
        Err (Http.BadBody body) ->
            if String.startsWith "dialogue_warming:" body then
                String.toInt (String.dropLeft (String.length "dialogue_warming:") body)

            else
                Nothing

        _ ->
            Nothing


update : Msg -> Model -> Maybe Api.Credentials -> ( Model, Cmd Msg, OutMsg )
update msg model maybeToken =
    case msg of
        SessionExpiryDetected ->
            ( model, Cmd.none, SessionExpired )

        SetTitle val ->
            ( { model | title = val, saving = NotAsked }, Cmd.none, NoOut )

        ToggleAssistant ->
            let
                opening =
                    not model.assistantOpen
            in
            -- Opening the panel is the strongest "about to ask" signal, so re-warm
            -- then (the idle window may have lapsed since the editor opened).
            ( { model | assistantOpen = opening }
            , if opening then
                warmupCmd maybeToken

              else
                Cmd.none
            , NoOut
            )

        SetBody val ->
            ( { model | body = val, saving = NotAsked }, Cmd.none, NoOut )

        SetVisibility val ->
            let
                vis =
                    case val of
                        "group" ->
                            Group

                        "platform" ->
                            Platform

                        "public" ->
                            Public

                        _ ->
                            Owner
            in
            ( { model | visibility = vis, saving = NotAsked }, Cmd.none, NoOut )

        SaveDraft ->
            case maybeToken of
                Just token ->
                    let
                        postData =
                            { title = model.title
                            , body = model.body
                            , visibility = visibilityToString model.visibility
                            }

                        cmd =
                            case model.mode of
                                New ->
                                    Effect.perform
                                        (Effect.authed (Api.createBlogPostRequest postData)
                                            token
                                            { onExpired = SessionExpiryDetected
                                            , onResponse =
                                                Api.resolveJson
                                                    (Decode.at [ "post", "id" ] Decode.string)
                                                    >> SaveCompleted
                                            }
                                        )

                                Edit postId ->
                                    Effect.perform
                                        (Effect.authed (Api.updateBlogPostRequest postId postData)
                                            token
                                            { onExpired = SessionExpiryDetected
                                            , onResponse =
                                                Api.resolveJson
                                                    (Decode.at [ "post", "id" ] Decode.string)
                                                    >> SaveCompleted
                                            }
                                        )
                    in
                    -- A save is a natural pause: fire one proactive nudge
                    -- through the SAME gated path as chat (no ungated path).
                    case model.mode of
                        Edit postId ->
                            if String.trim model.body /= "" && model.chatPending == Nothing then
                                ( { model | saving = Loading, chatPending = Just "Reflecting on your draft" }
                                , Cmd.batch
                                    [ cmd
                                    , Effect.perform
                                        (Effect.authed (Api.nudgeRequest postId model.body)
                                            token
                                            { onExpired = SessionExpiryDetected
                                            , onResponse = Api.resolveChat >> ChatReceived
                                            }
                                        )
                                    ]
                                , NoOut
                                )

                            else
                                ( { model | saving = Loading }, cmd, NoOut )

                        New ->
                            ( { model | saving = Loading }, cmd, NoOut )

                Nothing ->
                    ( model, Cmd.none, NoOut )

        Publish ->
            case maybeToken of
                Just token ->
                    let
                        postData =
                            { title = model.title
                            , body = model.body
                            , visibility = visibilityToString model.visibility
                            }
                    in
                    case model.mode of
                        Edit postId ->
                            ( { model | publishing = Loading, saving = Loading }
                            , Effect.perform
                                (Effect.authed (Api.updateBlogPostRequest postId postData)
                                    token
                                    { onExpired = SessionExpiryDetected
                                    , onResponse =
                                        Api.resolveJson (Decode.at [ "post", "id" ] Decode.string)
                                            >> SaveCompleted
                                    }
                                )
                            , NoOut
                            )

                        New ->
                            ( { model | publishing = Loading, saving = Loading }
                            , Effect.perform
                                (Effect.authed (Api.createBlogPostRequest postData)
                                    token
                                    { onExpired = SessionExpiryDetected
                                    , onResponse =
                                        Api.resolveJson (Decode.at [ "post", "id" ] Decode.string)
                                            >> SaveCompleted
                                    }
                                )
                            , NoOut
                            )

                Nothing ->
                    ( model, Cmd.none, NoOut )

        SaveCompleted result ->
            case result of
                Ok newId ->
                    let
                        newMode =
                            case model.mode of
                                New ->
                                    Edit newId

                                _ ->
                                    model.mode

                        postId =
                            case newMode of
                                Edit id ->
                                    id

                                New ->
                                    newId

                        publishCmd =
                            if model.publishing == Loading then
                                case maybeToken of
                                    Just token ->
                                        Effect.perform
                                            (Effect.authed (Api.publishBlogPostRequest postId)
                                                token
                                                { onExpired = SessionExpiryDetected
                                                , onResponse =
                                                    Api.resolveWhatever >> PublishCompleted postId
                                                }
                                            )

                                    Nothing ->
                                        Cmd.none

                            else
                                Cmd.none

                        -- Only the first SAVE-DRAFT of a new post asks the shell
                        -- to swap the URL to /blog/:id/edit. A first save via
                        -- PUBLISH is left alone: the publish flow owns the
                        -- completion (and the "View post" link), and re-routing
                        -- mid-publish would strand its result. A subsequent save
                        -- (already Edit) keeps its URL and its chat.
                        firstSaveOutMsg =
                            case ( model.mode, model.publishing ) of
                                ( New, Loading ) ->
                                    NoOut

                                ( New, _ ) ->
                                    DraftUrlReady newId

                                _ ->
                                    NoOut
                    in
                    ( { model | saving = Success (), mode = newMode }
                    , publishCmd
                    , firstSaveOutMsg
                    )

                Err err ->
                    let
                        -- ⛔ SETTLED BEFORE the error is classified. The 401 arm
                        -- used to return `model` untouched, leaving `saving` on
                        -- `Loading` — a disabled Save with no response ever
                        -- coming — and `SessionExpired` does not guarantee the
                        -- reader leaves this page: the deferred expiry net adopts
                        -- a token another tab refreshed and cancels the logout.
                        settled =
                            { model | saving = Failure err, publishing = NotAsked }
                    in
                    if Api.isUnauthorized err then
                        ( settled, Cmd.none, SessionExpired )

                    else
                        ( settled, Cmd.none, NoOut )

        PublishCompleted postId result ->
            case result of
                Ok _ ->
                    ( { model | publishing = Success (), publishedId = Just postId }
                    , Cmd.none
                    , NoOut
                    )

                Err err ->
                    let
                        -- Settled before classification, as above.
                        settled =
                            { model | publishing = Failure err }
                    in
                    if Api.isUnauthorized err then
                        ( settled, Cmd.none, SessionExpired )

                    else
                        ( settled, Cmd.none, NoOut )

        PostLoaded result ->
            case result of
                Ok post ->
                    ( { model
                        | title = post.title
                        , body = post.body
                        , visibility = post.visibility
                        , loading = Success ()
                      }
                    , Cmd.none
                    , NoOut
                    )

                Err err ->
                    let
                        -- Settled before classification, as above. On this arm
                        -- the stuck state is a spinner rather than a disabled
                        -- button, which is quieter and no more correct.
                        settled =
                            { model | loading = Failure err }
                    in
                    if Api.isUnauthorized err then
                        ( settled, Cmd.none, SessionExpired )

                    else
                        ( settled, Cmd.none, NoOut )

        SetChatInput val ->
            ( { model | chatInput = val }, Cmd.none, NoOut )

        SendChat ->
            let
                prompt =
                    String.trim model.chatInput
            in
            case ( model.mode, maybeToken ) of
                ( Edit postId, Just token ) ->
                    if prompt == "" || model.chatPending /= Nothing then
                        ( model, Cmd.none, NoOut )

                    else
                        ( { model | chatInput = "", chatPending = Just prompt }
                        , Effect.perform
                            (Effect.authed (Api.chatRequest postId prompt model.body)
                                token
                                { onExpired = SessionExpiryDetected
                                , onResponse = Api.resolveChat >> ChatReceived
                                }
                            )
                        , NoOut
                        )

                -- No postId to talk about (unsaved draft) or no session: the
                -- panel's New-mode hint already tells the reader to save first.
                _ ->
                    ( model, Cmd.none, NoOut )

        ChatReceived result ->
            case warmingSeconds result of
                Just seconds ->
                    -- A cold-start wait, not a real turn: start the countdown,
                    -- drop the "Thinking…" pending, and put the prompt back in
                    -- the input so retrying when warm is a single tap.
                    ( { model
                        | warming = Just seconds
                        , chatPending = Nothing
                        , chatInput = Maybe.withDefault model.chatInput model.chatPending
                      }
                    , Cmd.none
                    , NoOut
                    )

                Nothing ->
                    ( { model
                        | chatLog =
                            model.chatLog
                                ++ [ { prompt = Maybe.withDefault "" model.chatPending, reply = result } ]
                        , chatPending = Nothing
                        , warming = Nothing
                      }
                    , Cmd.none
                    , NoOut
                    )

        CountdownTick ->
            case model.warming of
                Just n ->
                    if n <= 1 then
                        ( { model | warming = Nothing }, Cmd.none, NoOut )

                    else
                        ( { model | warming = Just (n - 1) }, Cmd.none, NoOut )

                Nothing ->
                    ( model, Cmd.none, NoOut )

        HistoryLoaded (Ok turns) ->
            -- Restored exchanges go BEFORE anything sent this session, so the
            -- panel reads oldest-first when a draft is reopened. They are marked
            -- read-only (restoredCount) so no rating control is shown for them.
            ( { model
                | chatLog =
                    List.map (\t -> { prompt = t.prompt, reply = Ok t.turn }) turns
                        ++ model.chatLog
                , restoredCount = List.length turns
              }
            , Cmd.none
            , NoOut
            )

        HistoryLoaded (Err _) ->
            ( model, Cmd.none, NoOut )

        WarmupAcked ->
            -- Fire-and-forget: the warm-up is an optimization, so its outcome
            -- never changes the editor. Session expiry is handled via onExpired.
            ( model, Cmd.none, NoOut )

        RateTurn index rating ->
            case ( model.mode, maybeToken ) of
                ( Edit postId, Just token ) ->
                    -- One rating per turn: a tap on a turn already rated or
                    -- mid-flight is ignored; a failed rating may be retried.
                    case Dict.get index model.feedback of
                        Just Loading ->
                            ( model, Cmd.none, NoOut )

                        Just (Success ()) ->
                            ( model, Cmd.none, NoOut )

                        _ ->
                            ( { model | feedback = Dict.insert index Loading model.feedback }
                            , Effect.perform
                                (Effect.authed (Api.feedbackRequest postId index rating)
                                    token
                                    { onExpired = SessionExpiryDetected
                                    , onResponse = Api.resolveWhatever >> FeedbackSent index
                                    }
                                )
                            , NoOut
                            )

                -- No post to talk about, or no session: nothing to rate.
                _ ->
                    ( model, Cmd.none, NoOut )

        FeedbackSent index result ->
            let
                settled =
                    case result of
                        Ok () ->
                            Success ()

                        Err err ->
                            Failure err
            in
            ( { model | feedback = Dict.insert index settled model.feedback }
            , Cmd.none
            , NoOut
            )


view : Model -> Html Msg
view model =
    let
        heading =
            case model.mode of
                New ->
                    "New Post"

                Edit _ ->
                    "Edit Post"
    in
    div [ class "page page--blog-editor" ]
        [ h1 [ class "page__title" ] [ text heading ]
        , case model.loading of
            Failure _ ->
                p [ class "error" ] [ text "Could not load post. Please try again." ]

            Loading ->
                p [ class "loading" ] [ text "Loading..." ]

            _ ->
                div [ class "blog-editor__layout" ]
                    [ viewForm model
                    , viewAssistant model
                    ]
        ]


viewForm : Model -> Html Msg
viewForm model =
    div [ class "blog-editor__form" ]
        [ div [ class "form-field" ]
            [ label [ class "form-field__label" ] [ text "Title" ]
            , Html.input
                [ Html.Attributes.type_ "text"
                , class "form-field__input"
                , value model.title
                , onInput SetTitle
                , placeholder "Post title"
                ]
                []
            ]
        , div [ class "form-field" ]
            [ label [ class "form-field__label" ] [ text "Body" ]
            , textarea
                [ class "form-field__textarea"
                , value model.body
                , onInput SetBody
                , placeholder "Write your post here..."
                , rows 20
                ]
                []
            ]
        , div [ class "form-field" ]
            [ label [ class "form-field__label" ] [ text "Visibility" ]
            , select
                [ class "form-field__select"
                , onInput SetVisibility
                ]
                [ option [ value "owner", selected (model.visibility == Owner) ] [ text "Only me" ]
                , option [ value "group", selected (model.visibility == Group) ] [ text "Group" ]
                , option [ value "platform", selected (model.visibility == Platform) ] [ text "Platform" ]
                , option [ value "public", selected (model.visibility == Public) ] [ text "Public — anyone, and your syndication feed" ]
                ]
            ]
        , div [ class "blog-editor__actions" ]
            [ viewSaveButton model.saving
            , viewPublishButton model
            ]
        , viewFeedback model
        ]


{-| "Save Draft" and "Publish" are the same button in different clothes: the
same three `RemoteData` branches, differing only in weight and in the verb they
conjugate. Both go through `Components.SaveButton`, so the fix to its inert
`Success` branch reaches them too — a "Draft saved!" button that cannot save the
next edit is the same defect as a "Saved!" one that cannot.
-}
viewSaveButton : RemoteData Http.Error () -> Html Msg
viewSaveButton saving =
    SaveButton.view
        { state = saving
        , onSave = SaveDraft
        , label = "Save Draft"
        , busyLabel = "Saving…"
        , savedLabel = "Draft saved!"
        , variant = SaveButton.Secondary
        }


viewPublishButton : Model -> Html Msg
viewPublishButton model =
    SaveButton.view
        { state = model.publishing
        , onSave = Publish
        , label = "Publish"
        , busyLabel = "Publishing…"
        , savedLabel = "Published!"
        , variant = SaveButton.Primary
        }


viewFeedback : Model -> Html Msg
viewFeedback model =
    div []
        [ case model.saving of
            Failure _ ->
                p [ class "error" ] [ text "Could not save post. Please try again." ]

            _ ->
                text ""
        , case model.publishing of
            Failure (Http.BadStatus 422) ->
                -- The one publish failure the author can act on: a draft can be
                -- saved untitled, but it needs a title and some text to publish.
                p [ class "error" ] [ text "Add a title and some text before publishing." ]

            Failure _ ->
                p [ class "error" ] [ text "Could not publish post. Please try again." ]

            _ ->
                text ""

        -- After a successful publish, offer a way to the published post. Before
        -- this the editor showed "Published!" and left the reader stranded on
        -- /blog/new with no route to what they just published.
        , case model.publishedId of
            Just postId ->
                p [ class "blog-editor__published" ]
                    [ a [ href ("/blog/" ++ postId) ] [ text "View post" ] ]

            Nothing ->
                text ""
        ]


viewAssistant : Model -> Html Msg
viewAssistant model =
    let
        openClass =
            if model.assistantOpen then
                " writing-assistant-dock--open"

            else
                ""
    in
    div [ class ("writing-assistant-dock" ++ openClass) ]
        [ button
            [ class "writing-assistant-dock__handle"
            , type_ "button"
            , onClick ToggleAssistant
            , attribute "aria-expanded"
                (if model.assistantOpen then
                    "true"

                 else
                    "false"
                )
            , attribute "aria-label" "Open the writing assistant"
            ]
            [ text "Writing assistant" ]
        , aside [ class "writing-assistant writing-assistant-dock__panel" ]
            [ div [ class "writing-assistant-dock__header" ]
                [ h2 [ class "writing-assistant__title" ] [ text "Writing assistant" ]
                , button
                    [ class "writing-assistant-dock__close"
                    , type_ "button"
                    , onClick ToggleAssistant
                    , attribute "aria-label" "Close the writing assistant"
                    ]
                    [ text "×" ]
                ]
            , case model.mode of
                New ->
                    p [ class "writing-assistant__hint" ]
                        [ text "Save a draft first — then I can help you think this post through, grounded in your own writing." ]

                Edit _ ->
                    div [ class "writing-assistant__body" ]
                        [ viewChatLog model
                        , viewChatInput model
                        ]
            ]
        ]


viewChatLog : Model -> Html Msg
viewChatLog model =
    let
        pending =
            case model.chatPending of
                Just prompt ->
                    [ viewExchangeRow prompt viewThinking ]

                Nothing ->
                    []
    in
    case ( model.chatLog, model.chatPending ) of
        ( [], Nothing ) ->
            if model.writingAssistantAvailable then
                p [ class "writing-assistant__empty" ]
                    [ text "Ask a question and I'll help you work it out — I coach, I won't write it for you." ]

            else
                -- The offline notice under the disabled input carries the
                -- message; a cheerful invite above it would contradict it.
                text ""

        _ ->
            div [ class "writing-assistant__log" ]
                (List.indexedMap (viewExchange model.restoredCount model.feedback) model.chatLog ++ pending)


{-| `restoredCount` marks the first N turns as restored-from-history: read-only,
so `viewReply` is told they are not rateable (rating would post against the
current session under a shifted index).
-}
viewExchange : Int -> Dict Int (RemoteData Http.Error ()) -> Int -> ChatExchange -> Html Msg
viewExchange restoredCount feedback index exchange =
    viewExchangeRow exchange.prompt (viewReply (index >= restoredCount) index feedback exchange.reply)


viewExchangeRow : String -> Html Msg -> Html Msg
viewExchangeRow prompt reply =
    div [ class "writing-assistant__exchange" ]
        [ div [ class "writing-assistant__bubble writing-assistant__bubble--user" ] [ text prompt ]
        , reply
        ]


viewThinking : Html Msg
viewThinking =
    div [ class "writing-assistant__bubble writing-assistant__bubble--assistant writing-assistant__bubble--thinking" ]
        [ text "Thinking…" ]


viewReply : Bool -> Int -> Dict Int (RemoteData Http.Error ()) -> Result Http.Error Api.ChatTurn -> Html Msg
viewReply rateable index feedback reply =
    case reply of
        Ok turn ->
            viewTurn rateable index feedback turn

        Err (Http.BadStatus 403) ->
            -- The chat is consent-gated; a 403 here is `consent_required`, not a
            -- transient failure, so point the author at the fix rather than "retry".
            div [ class "writing-assistant__bubble writing-assistant__bubble--error" ]
                [ text "The writing assistant needs your consent — enable it in your privacy settings, then ask again." ]

        Err (Http.BadBody "dialogue_unavailable") ->
            -- The backend is down (not deployed, or a sustained outage). "Try
            -- again" would be a lie, so say it's offline instead.
            div [ class "writing-assistant__bubble writing-assistant__bubble--error" ]
                [ text "The writing assistant is offline right now." ]

        Err _ ->
            div [ class "writing-assistant__bubble writing-assistant__bubble--error" ]
                [ text "I couldn't answer that just now — try again in a moment." ]


{-| A completed assistant turn. A refusal (ghost-writing, verbatim) is NOT
dressed up as a normal answer: it gets its own boundary treatment that names the
line it won't cross, which is the anti-sycophantic point. A real answer carries
an honest grounding badge — straight off the server's `grounded` flag, which it
does not get to overstate — and its retrieved citation spans.
-}
viewTurn : Bool -> Int -> Dict Int (RemoteData Http.Error ()) -> Api.ChatTurn -> Html Msg
viewTurn rateable index feedback turn =
    case turn.refused of
        Just reason ->
            div [ class "writing-assistant__bubble writing-assistant__bubble--boundary" ]
                [ p [ class "writing-assistant__boundary-label" ] [ text (refusalLabel reason) ]
                , p [ class "writing-assistant__response" ] [ text turn.response ]
                , viewFeedbackRow rateable index feedback
                ]

        Nothing ->
            div [ class ("writing-assistant__bubble writing-assistant__bubble--assistant " ++ groundingSeam turn.groundedSource) ]
                [ p [ class "writing-assistant__response" ] [ text turn.response ]
                , viewGrounding turn
                , viewCitations turn
                , viewFeedbackRow rateable index feedback
                ]


{-| A short, plain header naming the boundary — not an apology, not agreeable
filler. The coaching redirect the server returned is shown below it as the
response body.
-}
refusalLabel : String -> String
refusalLabel reason =
    case reason of
        "ghostwriting" ->
            "I won't write it for you — but I'll help you think it through."

        "verbatim" ->
            "I won't read your own prose back to you."

        _ ->
            "That one I have to decline."


{-| The margin seam carries the grounding verdict at a glance: sage and solid
when the turn is rooted in the author's corpus, an inked-blue seam when it
leans on public sources, dashed and muted when it stands on neither — the same
honesty the grounding line states in words.
-}
groundingSeam : Maybe String -> String
groundingSeam groundedSource =
    case groundedSource of
        Just "corpus" ->
            "writing-assistant__bubble--grounded"

        Just "public" ->
            "writing-assistant__bubble--public"

        _ ->
            "writing-assistant__bubble--ungrounded"


{-| The server's grounding verdict, surfaced plainly on every answered turn.
The assistant does not get to claim it stands on the author's corpus when it
drew on the open web, nor claim either when it stood on nothing — each turn
says which arm carried it, in its own words.
-}
viewGrounding : Api.ChatTurn -> Html Msg
viewGrounding turn =
    case turn.groundedSource of
        Just "corpus" ->
            p [ class "writing-assistant__grounding writing-assistant__grounding--yes" ]
                [ text "Grounded in your corpus" ]

        Just "public" ->
            p [ class "writing-assistant__grounding writing-assistant__grounding--public" ]
                [ text "Drawn from public sources" ]

        _ ->
            p [ class "writing-assistant__grounding writing-assistant__grounding--no" ]
                [ text "Ungrounded — take this as a question, not a verdict" ]


viewCitations : Api.ChatTurn -> Html Msg
viewCitations turn =
    case turn.refused of
        Just _ ->
            text ""

        Nothing ->
            case ( turn.groundedSource, turn.publicSources ) of
                ( Just "public", first :: rest ) ->
                    div [ class "writing-assistant__sources" ]
                        (p [ class "writing-assistant__sources-label" ]
                            [ text "Drawn from public sources:" ]
                            :: List.map viewPublicSource (first :: rest)
                        )

                _ ->
                    case ( turn.groundedSource, turn.spans ) of
                        ( Just "corpus", [] ) ->
                            -- A RESTORED corpus turn: it was grounded (the badge
                            -- says so), but its span text is not persisted (§4b),
                            -- so it must not claim "no passages bore on this".
                            text ""

                        ( _, [] ) ->
                            p [ class "writing-assistant__citations writing-assistant__citations--none" ]
                                [ text "No passages from your own writing bore on this, so I'm asking rather than asserting." ]

                        ( _, spans ) ->
                            div [ class "writing-assistant__citations" ]
                                (p [ class "writing-assistant__citations-label" ]
                                    [ text (citationsLabel turn.grounded) ]
                                    :: List.map viewCitation spans
                                )


{-| The label over the retrieved spans tells the truth about how they were
used: a grounded turn leaned on them; an ungrounded one merely retrieved them
and wandered off, and must not claim otherwise.
-}
citationsLabel : Maybe Bool -> String
citationsLabel grounded =
    case grounded of
        Just True ->
            "Grounded in your own writing:"

        _ ->
            "Retrieved from your writing, but this turn doesn't lean on them:"


viewCitation : String -> Html Msg
viewCitation passage =
    blockquote [ class "writing-assistant__citation" ] [ text passage ]


{-| One cited public source, Perplexity-style: a titled link that opens in a
new tab, with the server's snippet beneath it so the author can weigh the
source before following it.
-}
viewPublicSource : Api.PublicSource -> Html Msg
viewPublicSource source =
    a
        [ class "writing-assistant__source"
        , href source.url
        , target "_blank"
        , rel "noopener noreferrer"
        ]
        [ span [ class "writing-assistant__source-title" ] [ text source.title ]
        , span [ class "writing-assistant__source-snippet" ] [ text source.snippet ]
        ]


{-| Per-turn feedback: usefulness, not enjoyment. Two buttons, no comment box
(friction the design deliberately omits). One rating settles the row to a quiet
acknowledgement; a failed send leaves the buttons live to retry.

`rateable` is False for turns restored from a prior session: rating one would
post against the current session under a shifted index, so those turns carry no
controls (they were already rateable when they were live).

-}
viewFeedbackRow : Bool -> Int -> Dict Int (RemoteData Http.Error ()) -> Html Msg
viewFeedbackRow rateable index feedback =
    if not rateable then
        text ""

    else
        viewRateableFeedbackRow index feedback


viewRateableFeedbackRow : Int -> Dict Int (RemoteData Http.Error ()) -> Html Msg
viewRateableFeedbackRow index feedback =
    case Dict.get index feedback of
        Just (Success ()) ->
            p [ class "writing-assistant__feedback-thanks" ]
                [ text "Noted — thank you." ]

        Just Loading ->
            div [ class "writing-assistant__feedback" ]
                [ feedbackButton index "up" True
                , feedbackButton index "down" True
                ]

        Just (Failure _) ->
            div [ class "writing-assistant__feedback" ]
                [ feedbackButton index "up" False
                , feedbackButton index "down" False
                , span [ class "writing-assistant__feedback-error" ]
                    [ text "Couldn't record that — try again." ]
                ]

        _ ->
            div [ class "writing-assistant__feedback" ]
                [ feedbackButton index "up" False
                , feedbackButton index "down" False
                ]


feedbackButton : Int -> String -> Bool -> Html Msg
feedbackButton index rating busy =
    let
        ( label_, aria ) =
            if rating == "up" then
                ( "Useful", "Mark this turn useful" )

            else
                ( "Not useful", "Mark this turn not useful" )
    in
    button
        [ class "writing-assistant__feedback-button"
        , type_ "button"
        , attribute "aria-label" aria
        , onClick (RateTurn index rating)
        , disabled busy
        ]
        [ text label_ ]


viewChatInput : Model -> Html Msg
viewChatInput model =
    let
        unavailable =
            not model.writingAssistantAvailable

        warmingNow =
            model.warming /= Nothing
    in
    div []
        [ div [ class "writing-assistant__input-row" ]
            [ textarea
                [ class "writing-assistant__input"
                , value model.chatInput
                , onInput SetChatInput
                , placeholder
                    (if unavailable then
                        "The assistant is offline right now."

                     else
                        "Ask for help thinking this through…"
                    )
                , rows 2
                , disabled unavailable
                ]
                []
            , button
                [ class "writing-assistant__send"
                , onClick SendChat

                -- Held while a cold start counts down (`warmingNow`) so the author
                -- waits rather than re-firing turns that just re-warm.
                , disabled
                    (unavailable
                        || warmingNow
                        || model.chatPending
                        /= Nothing
                        || String.trim model.chatInput
                        == ""
                    )
                ]
                [ text
                    (if model.chatPending /= Nothing then
                        "…"

                     else
                        "Ask"
                    )
                ]
            ]
        , viewInputNote model unavailable
        ]


{-| The single note under the input: the offline hint when the backend is down,
or a live cold-start countdown when a turn came back "warming", else nothing.
-}
viewInputNote : Model -> Bool -> Html Msg
viewInputNote model unavailable =
    if unavailable then
        -- Proactive: the separate dialogue service is down, so say so up front
        -- rather than letting the author send a turn that can only refuse.
        p [ class "writing-assistant__hint" ]
            [ text "The writing assistant is offline right now — your draft still saves and publishes." ]

    else
        case model.warming of
            Just seconds ->
                p [ class "writing-assistant__hint" ]
                    [ text ("Warming up — try again in " ++ formatCountdown seconds ++ ".") ]

            Nothing ->
                text ""


{-| Seconds as `M:SS` for the warm-up countdown, e.g. 118 → "1:58".
-}
formatCountdown : Int -> String
formatCountdown totalSeconds =
    let
        minutes =
            totalSeconds // 60

        seconds =
            modBy 60 totalSeconds

        pad n =
            if n < 10 then
                "0" ++ String.fromInt n

            else
                String.fromInt n
    in
    String.fromInt minutes ++ ":" ++ pad seconds
