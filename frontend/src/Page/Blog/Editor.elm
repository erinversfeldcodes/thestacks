module Page.Blog.Editor exposing
    ( Mode(..)
    , Model
    , Msg(..)
    , OutMsg(..)
    , init
    , update
    , view
    )

import Api
import Components.SaveButton as SaveButton
import Effect
import Html exposing (Html, a, aside, blockquote, button, div, h1, h2, label, option, p, select, text, textarea)
import Html.Attributes exposing (class, disabled, href, placeholder, rows, selected, value)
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
    | SetChatInput String
    | SendChat
    | ChatReceived (Result Http.Error Api.ChatTurn)


type OutMsg
    = NoOut
    | SessionExpired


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
            }

        cmd =
            case mode of
                Edit postId ->
                    Effect.perform
                        (Effect.public (Api.blogPostRequest postId)
                            maybeToken
                            Nothing
                            (Api.resolveJson
                                (Decode.field "post" Types.BlogPost.blogPostDecoder)
                                >> PostLoaded
                            )
                        )

                New ->
                    Cmd.none
    in
    ( case mode of
        Edit _ ->
            { baseModel | loading = Loading }

        New ->
            baseModel
    , cmd
    )


update : Msg -> Model -> Maybe Api.Credentials -> ( Model, Cmd Msg, OutMsg )
update msg model maybeToken =
    case msg of
        SessionExpiryDetected ->
            ( model, Cmd.none, SessionExpired )

        SetTitle val ->
            ( { model | title = val, saving = NotAsked }, Cmd.none, NoOut )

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
                    in
                    ( { model | saving = Success (), mode = newMode }
                    , publishCmd
                    , NoOut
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
                            (Effect.authed (Api.chatRequest postId prompt)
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
            ( { model
                | chatLog =
                    model.chatLog
                        ++ [ { prompt = Maybe.withDefault "" model.chatPending, reply = result } ]
                , chatPending = Nothing
              }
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
    aside [ class "writing-assistant" ]
        [ h2 [ class "writing-assistant__title" ] [ text "Writing assistant" ]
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
            p [ class "writing-assistant__empty" ]
                [ text "Ask a question and I'll help you work it out — I coach, I won't write it for you." ]

        _ ->
            div [ class "writing-assistant__log" ]
                (List.map viewExchange model.chatLog ++ pending)


viewExchange : ChatExchange -> Html Msg
viewExchange exchange =
    viewExchangeRow exchange.prompt (viewReply exchange.reply)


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


viewReply : Result Http.Error Api.ChatTurn -> Html Msg
viewReply reply =
    case reply of
        Ok turn ->
            viewTurn turn

        Err (Http.BadStatus 403) ->
            -- The chat is consent-gated; a 403 here is `consent_required`, not a
            -- transient failure, so point the author at the fix rather than "retry".
            div [ class "writing-assistant__bubble writing-assistant__bubble--error" ]
                [ text "The writing assistant needs your consent — enable it in your privacy settings, then ask again." ]

        Err _ ->
            div [ class "writing-assistant__bubble writing-assistant__bubble--error" ]
                [ text "I couldn't answer that just now — try again in a moment." ]


viewTurn : Api.ChatTurn -> Html Msg
viewTurn turn =
    div [ class "writing-assistant__bubble writing-assistant__bubble--assistant" ]
        [ p [ class "writing-assistant__response" ] [ text turn.response ]
        , viewCitations turn
        ]


viewCitations : Api.ChatTurn -> Html Msg
viewCitations turn =
    case turn.refused of
        Just _ ->
            text ""

        Nothing ->
            case turn.spans of
                [] ->
                    p [ class "writing-assistant__citations writing-assistant__citations--none" ]
                        [ text "No passages from your own writing bore on this, so I'm asking rather than asserting." ]

                spans ->
                    div [ class "writing-assistant__citations" ]
                        (p [ class "writing-assistant__citations-label" ]
                            [ text "Grounded in your own writing:" ]
                            :: List.map viewCitation spans
                        )


viewCitation : String -> Html Msg
viewCitation passage =
    blockquote [ class "writing-assistant__citation" ] [ text passage ]


viewChatInput : Model -> Html Msg
viewChatInput model =
    div [ class "writing-assistant__input-row" ]
        [ textarea
            [ class "writing-assistant__input"
            , value model.chatInput
            , onInput SetChatInput
            , placeholder "Ask for help thinking this through…"
            , rows 2
            ]
            []
        , button
            [ class "writing-assistant__send"
            , onClick SendChat
            , disabled (model.chatPending /= Nothing || String.trim model.chatInput == "")
            ]
            [ text
                (if model.chatPending /= Nothing then
                    "…"

                 else
                    "Ask"
                )
            ]
        ]
