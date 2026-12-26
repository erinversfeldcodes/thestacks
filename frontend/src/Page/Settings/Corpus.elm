module Page.Settings.Corpus exposing
    ( Model
    , Msg(..)
    , OutMsg(..)
    , init
    , initWithEffect
    , update
    , updateWithEffect
    , view
    )

{-| Import your own writing into the assistant's corpus, and annotate its chunks.

Two things live here, both behind the `writing_assistant` consent:

1.  **Import** a document (PDF/EPUB/DOCX/Markdown/plain text). The file is read
    in the browser as base64 and POSTed to `/api/writing/import`, which chunks
    and stores it encrypted; the works list refreshes to show the new one.
2.  **View and annotate** each imported work's chunks. Expanding a work fetches
    its chunks — `chunk_text` is the owner's DECRYPTED text, only ever sent to
    the owner — and each chunk carries an annotation (tags, a do-not-retrieve
    flag, a free-text note) the reader can edit. Saving re-posts the whole
    annotation; the endpoint is idempotent, so a checkbox toggle is just another
    post.

A 403 on the initial works fetch or on an import means the consent is off; the
page shows a prompt to enable it rather than a bare failure. A 403 is NOT an
expiry — only a 401 routes to `SessionExpired`, via `Effect.authed`'s
`onExpired`.

-}

import Api
import Dict exposing (Dict)
import Effect exposing (Effect)
import File exposing (File)
import File.Select as Select
import Html exposing (Html, a, button, div, h1, h2, input, label, li, p, span, text, textarea, ul)
import Html.Attributes exposing (checked, class, disabled, href, placeholder, type_, value)
import Html.Events exposing (onCheck, onClick, onInput)
import Http
import Navigation.Route as Route
import Task
import Types.RemoteData exposing (RemoteData(..))


type alias Model =
    { works : RemoteData Http.Error (List Api.CorpusWork)
    , picked : Maybe PickedFile
    , importing : RemoteData Http.Error ()
    , expanded : Maybe String
    , chunks : RemoteData Http.Error (List Api.CorpusChunk)
    , edits : Dict String ChunkEdit
    , saving : Dict String (RemoteData Http.Error ())
    , workEdits : Dict String ChunkEdit
    , workSaving : Dict String (RemoteData Http.Error ())
    , consentMissing : Bool
    , token : Maybe Api.Credentials
    }


{-| A file the reader has chosen but not yet imported. `format` is `Nothing`
when the extension is not one we accept (the Import button stays disabled and a
message says so); `content` is the base64 bytes, filled in asynchronously once
`File.toUrl` resolves.
-}
type alias PickedFile =
    { name : String
    , title : String
    , format : Maybe String
    , content : Maybe String
    }


{-| The editable copy of one chunk's annotation. `tagsText` is the raw
comma-separated string the reader types; it is split into tags only when saved.
`exemplarQuality` has no control here — it is carried through unchanged so a
save never silently clears it.
-}
type alias ChunkEdit =
    { tagsText : String
    , note : String
    , doNotRetrieve : Bool
    , exemplarQuality : Maybe Int
    }


type Msg
    = WorksReceived (Result Http.Error (List Api.CorpusWork))
    | ChooseFile
    | GotFile File
    | GotFileUrl String
    | TitleChanged String
    | ClearPicked
    | SubmitImport
    | ImportCompleted (Result Http.Error ())
    | ToggleWork String
    | ChunksReceived (Result Http.Error (List Api.CorpusChunk))
    | TagsChanged String String
    | NoteChanged String String
    | DoNotRetrieveToggled String Bool
    | ExemplarSet String (Maybe Int)
    | SaveAnnotation String
    | AnnotationSaved String (Result Http.Error ())
    | WorkTagsChanged String String
    | WorkNoteChanged String String
    | WorkDoNotRetrieveToggled String Bool
    | WorkExemplarSet String (Maybe Int)
    | SaveWorkAnnotation String
    | WorkAnnotationSaved String (Result Http.Error ())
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


{-| `init`, with its request as DATA rather than as a `Cmd`, mirroring the other
settings pages so a `ProgramTest` can feed this page a 401 and watch it route to
`SessionExpiryDetected`. The token is kept in the model because the import and
per-chunk save, fired later from `update`, need it too.
-}
initWithEffect : Maybe Api.Credentials -> ( Model, Effect Msg )
initWithEffect maybeToken =
    let
        model =
            { works = Loading
            , picked = Nothing
            , importing = NotAsked
            , expanded = Nothing
            , chunks = NotAsked
            , edits = Dict.empty
            , saving = Dict.empty
            , workEdits = Dict.empty
            , workSaving = Dict.empty
            , consentMissing = False
            , token = maybeToken
            }
    in
    case maybeToken of
        Just token ->
            ( model, worksEffect token )

        Nothing ->
            ( { model | works = NotAsked }, Effect.none )


worksEffect : Api.Credentials -> Effect Msg
worksEffect token =
    Effect.authed Api.getCorpusWorksRequest
        token
        { onExpired = SessionExpiryDetected
        , onResponse = Api.resolveJson Api.corpusWorksDecoder >> WorksReceived
        }


update : Msg -> Model -> ( Model, Cmd Msg, OutMsg )
update msg model =
    let
        ( newModel, effect, out ) =
            updateWithEffect msg model
    in
    ( newModel, Effect.perform effect, out )


{-| `update` with its requests as DATA rather than performed `Cmd`s, so a
`ProgramTest` can drive an import or a chunk save and read the plan it would
send. `update` is this composed with `Effect.perform`; nothing else performs.
-}
updateWithEffect : Msg -> Model -> ( Model, Effect Msg, OutMsg )
updateWithEffect msg model =
    case msg of
        SessionExpiryDetected ->
            ( model, Effect.none, SessionExpired )

        WorksReceived (Ok works) ->
            ( { model | works = Success works, consentMissing = False }, Effect.none, NoOut )

        WorksReceived (Err err) ->
            if isConsentError err then
                ( { model | consentMissing = True, works = NotAsked }, Effect.none, NoOut )

            else
                ( { model | works = Failure err }, Effect.none, NoOut )

        ChooseFile ->
            ( model, Effect.Custom (Select.file acceptedMimes GotFile), NoOut )

        GotFile file ->
            ( { model
                | picked =
                    Just
                        { name = File.name file
                        , title = File.name file
                        , format = deriveFormat (File.name file)
                        , content = Nothing
                        }
                , importing = NotAsked
              }
            , Effect.Custom (Task.perform GotFileUrl (File.toUrl file))
            , NoOut
            )

        GotFileUrl dataUrl ->
            case model.picked of
                Just picked ->
                    ( { model | picked = Just { picked | content = Just (base64Of dataUrl) } }
                    , Effect.none
                    , NoOut
                    )

                Nothing ->
                    ( model, Effect.none, NoOut )

        TitleChanged title ->
            case model.picked of
                Just picked ->
                    ( { model | picked = Just { picked | title = title } }, Effect.none, NoOut )

                Nothing ->
                    ( model, Effect.none, NoOut )

        ClearPicked ->
            ( { model | picked = Nothing, importing = NotAsked }, Effect.none, NoOut )

        SubmitImport ->
            case ( model.picked, model.token ) of
                ( Just picked, Just token ) ->
                    case ( picked.format, picked.content ) of
                        ( Just format, Just content ) ->
                            ( { model | importing = Loading }
                            , Effect.authed
                                (Api.importWritingRequest
                                    { title = picked.title, format = format, content = content }
                                )
                                token
                                { onExpired = SessionExpiryDetected
                                , onResponse = Api.resolveWhatever >> ImportCompleted
                                }
                            , NoOut
                            )

                        _ ->
                            ( model, Effect.none, NoOut )

                _ ->
                    ( model, Effect.none, NoOut )

        ImportCompleted (Ok ()) ->
            case model.token of
                Just token ->
                    ( { model | importing = Success (), picked = Nothing, works = Loading }
                    , worksEffect token
                    , NoOut
                    )

                Nothing ->
                    ( { model | importing = Success (), picked = Nothing }, Effect.none, NoOut )

        ImportCompleted (Err err) ->
            if isConsentError err then
                ( { model | consentMissing = True, importing = NotAsked }, Effect.none, NoOut )

            else
                ( { model | importing = Failure err }, Effect.none, NoOut )

        ToggleWork workId ->
            if model.expanded == Just workId then
                ( { model | expanded = Nothing }, Effect.none, NoOut )

            else
                let
                    seeded =
                        { model | workEdits = seedWorkEdit workId model.works model.workEdits }
                in
                case model.token of
                    Just token ->
                        ( { seeded | expanded = Just workId, chunks = Loading }
                        , Effect.authed (Api.getCorpusChunksRequest workId)
                            token
                            { onExpired = SessionExpiryDetected
                            , onResponse = Api.resolveJson Api.corpusChunksDecoder >> ChunksReceived
                            }
                        , NoOut
                        )

                    Nothing ->
                        ( { seeded | expanded = Just workId }, Effect.none, NoOut )

        ChunksReceived (Ok chunks) ->
            ( { model | chunks = Success chunks, edits = seedEdits chunks }, Effect.none, NoOut )

        ChunksReceived (Err err) ->
            ( { model | chunks = Failure err }, Effect.none, NoOut )

        TagsChanged id newValue ->
            ( { model | edits = updateEdit id (\e -> { e | tagsText = newValue }) model.edits }
            , Effect.none
            , NoOut
            )

        NoteChanged id newValue ->
            ( { model | edits = updateEdit id (\e -> { e | note = newValue }) model.edits }
            , Effect.none
            , NoOut
            )

        DoNotRetrieveToggled id newValue ->
            saveWith id
                { model | edits = updateEdit id (\e -> { e | doNotRetrieve = newValue }) model.edits }

        ExemplarSet id quality ->
            ( { model | edits = updateEdit id (\e -> { e | exemplarQuality = quality }) model.edits }
            , Effect.none
            , NoOut
            )

        SaveAnnotation id ->
            saveWith id model

        AnnotationSaved id (Ok ()) ->
            ( { model | saving = Dict.insert id (Success ()) model.saving }, Effect.none, NoOut )

        AnnotationSaved id (Err err) ->
            ( { model | saving = Dict.insert id (Failure err) model.saving }, Effect.none, NoOut )

        WorkTagsChanged id newValue ->
            ( { model | workEdits = updateEdit id (\e -> { e | tagsText = newValue }) model.workEdits }
            , Effect.none
            , NoOut
            )

        WorkNoteChanged id newValue ->
            ( { model | workEdits = updateEdit id (\e -> { e | note = newValue }) model.workEdits }
            , Effect.none
            , NoOut
            )

        WorkDoNotRetrieveToggled id newValue ->
            saveWorkWith id
                { model | workEdits = updateEdit id (\e -> { e | doNotRetrieve = newValue }) model.workEdits }

        WorkExemplarSet id quality ->
            ( { model | workEdits = updateEdit id (\e -> { e | exemplarQuality = quality }) model.workEdits }
            , Effect.none
            , NoOut
            )

        SaveWorkAnnotation id ->
            saveWorkWith id model

        WorkAnnotationSaved id (Ok ()) ->
            ( { model | workSaving = Dict.insert id (Success ()) model.workSaving }, Effect.none, NoOut )

        WorkAnnotationSaved id (Err err) ->
            ( { model | workSaving = Dict.insert id (Failure err) model.workSaving }, Effect.none, NoOut )


{-| Post the full annotation for one chunk and mark it as saving. Shared by the
explicit Save button and the do-not-retrieve toggle — both send all four fields,
because the endpoint replaces the annotation wholesale.
-}
saveWith : String -> Model -> ( Model, Effect Msg, OutMsg )
saveWith id model =
    case ( model.token, Dict.get id model.edits ) of
        ( Just token, Just edit ) ->
            ( { model | saving = Dict.insert id Loading model.saving }
            , Effect.authed
                (Api.annotateChunkRequest id
                    { tags = parseTags edit.tagsText
                    , exemplarQuality = edit.exemplarQuality
                    , doNotRetrieve = edit.doNotRetrieve
                    , note = noteValue edit.note
                    }
                )
                token
                { onExpired = SessionExpiryDetected
                , onResponse = Api.resolveWhatever >> AnnotationSaved id
                }
            , NoOut
            )

        _ ->
            ( model, Effect.none, NoOut )


{-| Post the full annotation for one WHOLE work and mark it as saving — the
work-level counterpart of `saveWith`. Reads `workEdits` (seeded on expand so a
field change is never a no-op) and posts to the work-annotation endpoint; shared
by the work's explicit Save button and its do-not-retrieve toggle.
-}
saveWorkWith : String -> Model -> ( Model, Effect Msg, OutMsg )
saveWorkWith id model =
    case ( model.token, Dict.get id model.workEdits ) of
        ( Just token, Just edit ) ->
            ( { model | workSaving = Dict.insert id Loading model.workSaving }
            , Effect.authed
                (Api.annotateWorkRequest id
                    { tags = parseTags edit.tagsText
                    , exemplarQuality = edit.exemplarQuality
                    , doNotRetrieve = edit.doNotRetrieve
                    , note = noteValue edit.note
                    }
                )
                token
                { onExpired = SessionExpiryDetected
                , onResponse = Api.resolveWhatever >> WorkAnnotationSaved id
                }
            , NoOut
            )

        _ ->
            ( model, Effect.none, NoOut )


isConsentError : Http.Error -> Bool
isConsentError err =
    err == Http.BadStatus 403


acceptedMimes : List String
acceptedMimes =
    [ "application/pdf"
    , "application/epub+zip"
    , "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
    , "text/markdown"
    , "text/plain"
    ]


{-| The import format derived from a filename's extension, or `Nothing` for an
extension we do not accept. The server is the authority — this only keeps a
plainly-wrong file from being sent at all.
-}
deriveFormat : String -> Maybe String
deriveFormat name =
    case name |> String.split "." |> List.reverse |> List.head |> Maybe.map String.toLower of
        Just "pdf" ->
            Just "pdf"

        Just "epub" ->
            Just "epub"

        Just "docx" ->
            Just "docx"

        Just "md" ->
            Just "md"

        Just "txt" ->
            Just "txt"

        _ ->
            Nothing


{-| The base64 payload of a `data:` URL — everything after the first
`";base64,"`. `File.toUrl` always produces that shape for a binary file; a URL
without the marker is returned unchanged rather than guessed at.
-}
base64Of : String -> String
base64Of dataUrl =
    case String.indexes ";base64," dataUrl of
        first :: _ ->
            String.dropLeft (first + String.length ";base64,") dataUrl

        [] ->
            dataUrl


parseTags : String -> List String
parseTags raw =
    raw
        |> String.split ","
        |> List.map String.trim
        |> List.filter (not << String.isEmpty)


{-| A note is `Nothing` when blank, so clearing the textarea clears the note on
the server rather than storing an empty string.
-}
noteValue : String -> Maybe String
noteValue raw =
    if String.trim raw == "" then
        Nothing

    else
        Just raw


seedEdits : List Api.CorpusChunk -> Dict String ChunkEdit
seedEdits chunks =
    chunks
        |> List.map (\c -> ( c.id, editFromChunk c ))
        |> Dict.fromList


editFromChunk : Api.CorpusChunk -> ChunkEdit
editFromChunk chunk =
    { tagsText = String.join ", " chunk.tags
    , note = Maybe.withDefault "" chunk.note
    , doNotRetrieve = chunk.doNotRetrieve
    , exemplarQuality = chunk.exemplarQuality
    }


{-| The editable copy of a WHOLE work's own annotation — the work-level mirror
of `editFromChunk`.
-}
editFromWork : Api.CorpusWork -> ChunkEdit
editFromWork work =
    { tagsText = String.join ", " work.tags
    , note = Maybe.withDefault "" work.note
    , doNotRetrieve = work.doNotRetrieve
    , exemplarQuality = work.exemplarQuality
    }


{-| Seed the work edit for `workId` from the loaded works list, but only if it is
not already there — so expanding a work a second time keeps any in-progress
edits. Seeding on expand is what makes a later field change a real update:
`updateEdit` no-ops on a key that is absent, so an unseeded `workEdits` would
silently swallow every keystroke.
-}
seedWorkEdit : String -> RemoteData Http.Error (List Api.CorpusWork) -> Dict String ChunkEdit -> Dict String ChunkEdit
seedWorkEdit workId works workEdits =
    if Dict.member workId workEdits then
        workEdits

    else
        case works of
            Success list ->
                case list |> List.filter (\w -> w.id == workId) |> List.head of
                    Just work ->
                        Dict.insert workId (editFromWork work) workEdits

                    Nothing ->
                        workEdits

            _ ->
                workEdits


updateEdit : String -> (ChunkEdit -> ChunkEdit) -> Dict String ChunkEdit -> Dict String ChunkEdit
updateEdit id f edits =
    Dict.update id (Maybe.map f) edits


view : Model -> Html Msg
view model =
    div [ class "page page--settings" ]
        [ h1 [ class "page__title" ] [ text "Writing corpus" ]
        , p [ class "settings-section__desc" ]
            [ text "Import your own writing so the assistant can draw on how you write. Each document is chunked and stored encrypted — only you can read it back here. Annotate a chunk to steer what the assistant may draw from." ]
        , if model.consentMissing then
            viewConsentRequired

          else
            div [ class "wa-corpus" ]
                [ viewImport model
                , viewWorks model
                ]
        ]


viewConsentRequired : Html Msg
viewConsentRequired =
    div [ class "wa-corpus__consent" ]
        [ p [ class "wa-corpus__consent-text" ]
            [ text "Your writing corpus is part of the writing assistant, which is off for your account. Turn it on under "
            , a [ href (Route.toPath Route.SettingsPrivacy), class "wa-corpus__consent-link" ]
                [ text "enable the writing assistant" ]
            , text " to import documents and annotate their chunks."
            ]
        ]


viewImport : Model -> Html Msg
viewImport model =
    div [ class "wa-corpus__import" ]
        [ h2 [ class "wa-corpus__heading" ] [ text "Import a document" ]
        , case model.picked of
            Nothing ->
                button [ class "btn btn--secondary", onClick ChooseFile ]
                    [ text "Choose a file" ]

            Just picked ->
                viewPicked model picked
        , viewImportState model.importing
        ]


viewPicked : Model -> PickedFile -> Html Msg
viewPicked model picked =
    div [ class "wa-corpus__picked" ]
        [ label [ class "wa-corpus__field" ]
            [ span [ class "wa-corpus__field-label" ] [ text "Title" ]
            , input
                [ class "form-field__input"
                , type_ "text"
                , value picked.title
                , onInput TitleChanged
                ]
                []
            ]
        , case picked.format of
            Just format ->
                p [ class "wa-corpus__format" ]
                    [ text ("Format: " ++ String.toUpper format) ]

            Nothing ->
                p [ class "wa-corpus__format-error" ]
                    [ text (picked.name ++ " is not a format we can import. Choose a PDF, EPUB, DOCX, Markdown (.md) or plain-text (.txt) file.") ]
        , div [ class "wa-corpus__picked-actions" ]
            [ button
                [ class "btn btn--primary"
                , onClick SubmitImport
                , disabled (not (canImport model picked))
                ]
                [ text "Import" ]
            , button [ class "btn btn--ghost", onClick ClearPicked ]
                [ text "Cancel" ]
            ]
        ]


canImport : Model -> PickedFile -> Bool
canImport model picked =
    (picked.format /= Nothing)
        && (picked.content /= Nothing)
        && (String.trim picked.title /= "")
        && (model.importing /= Loading)


viewImportState : RemoteData Http.Error () -> Html Msg
viewImportState importing =
    case importing of
        Loading ->
            div [ class "loading" ] [ text "Importing your document..." ]

        Failure _ ->
            p [ class "error" ] [ text "That import did not go through. Check the file and try again." ]

        _ ->
            text ""


viewWorks : Model -> Html Msg
viewWorks model =
    div [ class "wa-corpus__works" ]
        [ h2 [ class "wa-corpus__heading" ] [ text "Your works" ]
        , case model.works of
            NotAsked ->
                text ""

            Loading ->
                div [ class "loading" ] [ text "Loading your works..." ]

            Failure _ ->
                p [ class "error" ] [ text "We could not load your corpus. Reload the page to try again." ]

            Success [] ->
                p [ class "wa-corpus__empty" ] [ text "You have not imported anything yet." ]

            Success works ->
                ul [ class "wa-corpus__list" ] (List.map (viewWork model) works)
        ]


viewWork : Model -> Api.CorpusWork -> Html Msg
viewWork model work =
    li [ class "wa-corpus__work" ]
        [ button [ class "wa-corpus__work-header", onClick (ToggleWork work.id) ]
            [ span [ class "wa-corpus__work-title" ] [ text work.title ]
            , span [ class "wa-corpus__work-meta" ] [ text (workMeta work) ]
            ]
        , if model.expanded == Just work.id then
            div [ class "wa-corpus__work-body" ]
                [ viewWorkAnnotation model work
                , viewChunks model
                ]

          else
            text ""
        ]


{-| The whole-work annotation editor shown above the chunk list when a work is
expanded. Reads `workEdits` (seeded on expand), falling back to the work's own
stored annotation so it renders correctly even before any edit is made.
-}
viewWorkAnnotation : Model -> Api.CorpusWork -> Html Msg
viewWorkAnnotation model work =
    let
        edit =
            Dict.get work.id model.workEdits
                |> Maybe.withDefault (editFromWork work)
    in
    div [ class "wa-corpus__work-annotation" ]
        [ h2 [ class "wa-corpus__work-annotation-heading" ] [ text "Annotate the whole work" ]
        , label [ class "wa-corpus__toggle" ]
            [ input
                [ type_ "checkbox"
                , checked edit.doNotRetrieve
                , onCheck (WorkDoNotRetrieveToggled work.id)
                ]
                []
            , span [ class "wa-corpus__toggle-label" ] [ text "Do not retrieve this work" ]
            ]
        , label [ class "wa-corpus__field" ]
            [ span [ class "wa-corpus__field-label" ] [ text "Tags" ]
            , input
                [ class "form-field__input"
                , type_ "text"
                , value edit.tagsText
                , placeholder "comma, separated, tags"
                , onInput (WorkTagsChanged work.id)
                ]
                []
            ]
        , label [ class "wa-corpus__field" ]
            [ span [ class "wa-corpus__field-label" ] [ text "Note" ]
            , textarea
                [ class "form-field__textarea"
                , value edit.note
                , onInput (WorkNoteChanged work.id)
                ]
                []
            ]
        , viewExemplar (WorkExemplarSet work.id) edit.exemplarQuality
        , div [ class "wa-corpus__chunk-actions" ]
            [ button
                [ class "btn btn--secondary"
                , onClick (SaveWorkAnnotation work.id)
                , disabled (Dict.get work.id model.workSaving == Just Loading)
                ]
                [ text "Save" ]
            , viewSaveState (Dict.get work.id model.workSaving)
            ]
        ]


workMeta : Api.CorpusWork -> String
workMeta work =
    [ String.toUpper work.sourceFormat
    , work.importedAt
    , chunkLabel work.chunkCount
    ]
        |> String.join " · "


chunkLabel : Int -> String
chunkLabel count =
    if count == 1 then
        "1 chunk"

    else
        String.fromInt count ++ " chunks"


viewChunks : Model -> Html Msg
viewChunks model =
    case model.chunks of
        NotAsked ->
            text ""

        Loading ->
            div [ class "loading" ] [ text "Loading chunks..." ]

        Failure _ ->
            p [ class "error" ] [ text "We could not load this work's chunks. Close it and open it again to retry." ]

        Success [] ->
            p [ class "wa-corpus__empty" ] [ text "This work has no chunks." ]

        Success chunks ->
            ul [ class "wa-corpus__chunks" ] (List.map (viewChunk model) chunks)


viewChunk : Model -> Api.CorpusChunk -> Html Msg
viewChunk model chunk =
    let
        edit =
            Dict.get chunk.id model.edits
                |> Maybe.withDefault (editFromChunk chunk)
    in
    li [ class "wa-corpus__chunk" ]
        [ p [ class "wa-corpus__chunk-text" ] [ text (preview chunk.chunkText) ]
        , label [ class "wa-corpus__toggle" ]
            [ input
                [ type_ "checkbox"
                , checked edit.doNotRetrieve
                , onCheck (DoNotRetrieveToggled chunk.id)
                ]
                []
            , span [ class "wa-corpus__toggle-label" ] [ text "Do not retrieve this chunk" ]
            ]
        , label [ class "wa-corpus__field" ]
            [ span [ class "wa-corpus__field-label" ] [ text "Tags" ]
            , input
                [ class "form-field__input"
                , type_ "text"
                , value edit.tagsText
                , placeholder "comma, separated, tags"
                , onInput (TagsChanged chunk.id)
                ]
                []
            ]
        , label [ class "wa-corpus__field" ]
            [ span [ class "wa-corpus__field-label" ] [ text "Note" ]
            , textarea
                [ class "form-field__textarea"
                , value edit.note
                , onInput (NoteChanged chunk.id)
                ]
                []
            ]
        , viewExemplar (ExemplarSet chunk.id) edit.exemplarQuality
        , div [ class "wa-corpus__chunk-actions" ]
            [ button
                [ class "btn btn--secondary"
                , onClick (SaveAnnotation chunk.id)
                , disabled (Dict.get chunk.id model.saving == Just Loading)
                ]
                [ text "Save" ]
            , viewSaveState (Dict.get chunk.id model.saving)
            ]
        ]


{-| The exemplar-quality control, shared by the chunk editor and the work-level
annotation. Five buttons 1..5 set the rating through `toMsg (Just n)`; the
selected one carries an extra `--on` class (a plain concatenated `class` string,
so a mutation that drops it is visible). Clear sends `toMsg Nothing` and is
disabled when nothing is set.
-}
viewExemplar : (Maybe Int -> Msg) -> Maybe Int -> Html Msg
viewExemplar toMsg current =
    div [ class "wa-corpus__exemplar" ]
        [ span [ class "wa-corpus__field-label" ] [ text "Exemplar quality" ]
        , div [ class "wa-corpus__exemplar-scale" ]
            (List.map (exemplarStar toMsg current) (List.range 1 5)
                ++ [ button
                        [ class "wa-corpus__exemplar-clear"
                        , type_ "button"
                        , onClick (toMsg Nothing)
                        , disabled (current == Nothing)
                        ]
                        [ text "Clear" ]
                   ]
            )
        ]


exemplarStar : (Maybe Int -> Msg) -> Maybe Int -> Int -> Html Msg
exemplarStar toMsg current n =
    let
        selectedClass =
            if current == Just n then
                " wa-corpus__exemplar-star--on"

            else
                ""
    in
    button
        [ class ("wa-corpus__exemplar-star" ++ selectedClass)
        , type_ "button"
        , onClick (toMsg (Just n))
        ]
        [ text (String.fromInt n) ]


preview : String -> String
preview chunkText =
    if String.length chunkText > 240 then
        String.left 240 chunkText ++ "…"

    else
        chunkText


viewSaveState : Maybe (RemoteData Http.Error ()) -> Html Msg
viewSaveState state =
    case state of
        Just Loading ->
            span [ class "wa-corpus__save-state" ] [ text "Saving..." ]

        Just (Success ()) ->
            span [ class "wa-corpus__save-state" ] [ text "Saved" ]

        Just (Failure _) ->
            span [ class "error" ] [ text "Save failed — try again." ]

        _ ->
            text ""
