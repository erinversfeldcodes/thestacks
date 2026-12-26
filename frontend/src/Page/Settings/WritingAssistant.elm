module Page.Settings.WritingAssistant exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
    , initWithEffect
    , update
    , updateWithEffect
    , view
    )

{-| View and delete your own writing-assistant sessions.

Lists the authenticated reader's own writing-assistant sessions (when each
began, its topic, the model that answered, and how many pieces of feedback they
left) fetched from `GET /api/writing-assistant/sessions`, and lets them delete
any one behind a confirm step. No prompt or response text is ever sent to the
client — only the session's metadata — so none is shown here.

-}

import Api exposing (AssistantSession)
import Dict exposing (Dict)
import Effect exposing (Effect)
import Html exposing (Html, button, div, h1, li, p, span, text, ul)
import Html.Attributes exposing (class, disabled)
import Html.Events exposing (onClick)
import Http
import Types.RemoteData exposing (RemoteData(..))


type alias Model =
    { sessions : RemoteData Http.Error (List AssistantSession)
    , deleting : Dict String (RemoteData Http.Error ())
    , confirming : Maybe String
    , token : Maybe Api.Credentials
    }


type Msg
    = SessionsReceived (Result Http.Error (List AssistantSession))
    | RequestDelete String
    | CancelDelete
    | DeleteSession String
    | SessionDeleted String (Result Http.Error ())
    | SessionExpiryDetected


type OutMsg
    = NoOut
    | SessionExpired


init : Maybe Api.Credentials -> ( Model, Cmd Msg )
init maybeToken =
    let
        ( model, effect ) =
            initWithEffect maybeToken
    in
    ( model, Effect.perform effect )


{-| `init`, with its request as DATA rather than as a `Cmd` — the same shape the
other settings pages carry so a `ProgramTest` can feed this page a 401 and watch
it route to `SessionExpiryDetected`. The token is kept in the model because the
per-row delete, fired later from `update`, needs it too.
-}
initWithEffect : Maybe Api.Credentials -> ( Model, Effect Msg )
initWithEffect maybeToken =
    let
        model =
            { sessions = Loading
            , deleting = Dict.empty
            , confirming = Nothing
            , token = maybeToken
            }
    in
    case maybeToken of
        Just token ->
            ( model
            , Effect.authed Api.getAssistantSessionsRequest
                token
                { onExpired = SessionExpiryDetected
                , onResponse =
                    Api.resolveJson Api.assistantSessionsDecoder >> SessionsReceived
                }
            )

        Nothing ->
            ( { model | sessions = NotAsked }, Effect.none )


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    let
        ( newModel, effect, out ) =
            updateWithEffect msg model
    in
    ( newModel, Effect.perform effect, out )


{-| `update` with its requests as DATA rather than performed `Cmd`s, so a
`ProgramTest` can drive a delete and read the plan it would send. `update` is
this composed with `Effect.perform`; nothing else performs.
-}
updateWithEffect : Msg -> Model -> ( Model, Effect Msg, OutMsg )
updateWithEffect msg model =
    case msg of
        SessionExpiryDetected ->
            ( model, Effect.none, SessionExpired )

        SessionsReceived result ->
            case result of
                Ok sessions ->
                    ( { model | sessions = Success sessions }, Effect.none, NoOut )

                Err err ->
                    ( { model | sessions = Failure err }, Effect.none, NoOut )

        RequestDelete id ->
            ( { model | confirming = Just id }, Effect.none, NoOut )

        CancelDelete ->
            ( { model | confirming = Nothing }, Effect.none, NoOut )

        DeleteSession id ->
            case model.token of
                Just token ->
                    ( { model
                        | confirming = Nothing
                        , deleting = Dict.insert id Loading model.deleting
                      }
                    , Effect.authed (Api.deleteAssistantSessionRequest id)
                        token
                        { onExpired = SessionExpiryDetected
                        , onResponse = Api.resolveWhatever >> SessionDeleted id
                        }
                    , NoOut
                    )

                Nothing ->
                    ( model, Effect.none, NoOut )

        SessionDeleted id result ->
            case result of
                Ok () ->
                    ( { model
                        | sessions = removeSession id model.sessions
                        , deleting = Dict.remove id model.deleting
                      }
                    , Effect.none
                    , NoOut
                    )

                Err err ->
                    ( { model | deleting = Dict.insert id (Failure err) model.deleting }
                    , Effect.none
                    , NoOut
                    )


removeSession : String -> RemoteData Http.Error (List AssistantSession) -> RemoteData Http.Error (List AssistantSession)
removeSession id data =
    case data of
        Success sessions ->
            Success (List.filter (\session -> session.id /= id) sessions)

        other ->
            other


view : Model -> Html Msg
view model =
    div [ class "page page--settings" ]
        [ h1 [ class "page__title" ] [ text "Writing assistant" ]
        , p [ class "settings-section__desc" ]
            [ text "Your past writing-assistant sessions. The prompts and replies are never kept here — only when each began, what it was about, and the feedback you left. Delete any you no longer want us to keep." ]
        , viewContent model
        ]


viewContent : Model -> Html Msg
viewContent model =
    case model.sessions of
        NotAsked ->
            text ""

        Loading ->
            div [ class "loading" ] [ text "Loading your writing-assistant sessions..." ]

        Failure _ ->
            p [ class "error" ] [ text "Failed to load your writing-assistant sessions. Please try again." ]

        Success sessions ->
            if List.isEmpty sessions then
                p [ class "wa-sessions__empty" ] [ text "You have no writing-assistant sessions yet." ]

            else
                ul [ class "wa-sessions__list" ]
                    (List.map (viewSession model) sessions)


viewSession : Model -> AssistantSession -> Html Msg
viewSession model session =
    li [ class "wa-sessions__item" ]
        [ div [ class "wa-sessions__meta" ]
            [ span [ class "wa-sessions__topic" ]
                [ text (Maybe.withDefault "Untitled session" session.topic) ]
            , span [ class "wa-sessions__detail" ]
                [ text (sessionDetail session) ]
            ]
        , viewControls model session
        ]


sessionDetail : AssistantSession -> String
sessionDetail session =
    [ session.startedAt
    , Maybe.withDefault "unknown model" session.model
    , feedbackLabel session.feedbackCount
    ]
        |> String.join " · "


feedbackLabel : Int -> String
feedbackLabel count =
    if count == 1 then
        "1 note"

    else
        String.fromInt count ++ " notes"


viewControls : Model -> AssistantSession -> Html Msg
viewControls model session =
    case Dict.get session.id model.deleting of
        Just Loading ->
            div [ class "wa-sessions__controls" ]
                [ button [ class "btn btn--danger btn--disabled", disabled True ]
                    [ text "Deleting..." ]
                ]

        Just (Failure _) ->
            div [ class "wa-sessions__controls" ]
                [ span [ class "error" ] [ text "Delete failed." ]
                , button [ class "btn btn--danger", onClick (DeleteSession session.id) ]
                    [ text "Retry" ]
                ]

        _ ->
            if model.confirming == Just session.id then
                div [ class "wa-sessions__controls" ]
                    [ button [ class "btn btn--danger", onClick (DeleteSession session.id) ]
                        [ text "Confirm delete" ]
                    , button [ class "btn btn--secondary", onClick CancelDelete ]
                        [ text "Cancel" ]
                    ]

            else
                div [ class "wa-sessions__controls" ]
                    [ button [ class "btn btn--danger", onClick (RequestDelete session.id) ]
                        [ text "Delete" ]
                    ]
